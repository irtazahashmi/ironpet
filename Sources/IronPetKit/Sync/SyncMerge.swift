import Foundation

/// The merge engine of peer sync: decides which changes of a batch from another node win against what this node's log holds. It is pure:
/// `merge` takes the log's state as values and returns what to write, so the Mac (`IronPetCore`) and the standalone iPhone run the same
/// rules on their own tables. `SyncLog.merge(_:_:now:)` reads that state from `sync_changes` and `sync_versions` and writes the result.
///
/// The rules, per row of `sync_versions`:
/// - A `set` wins when its version is higher than the field's stored version.
/// - An `append` adds its entry, or replaces the entry with the same id when its version is higher.
/// - A `delete` keeps a tombstone at the highest delete version seen. Deletes are final: a `set` or `append` to a record with a
///   tombstone is dropped, whatever its version, so a late edit never brings a record back. A memory page, claim or link
///   (`SyncLog.revivable`) keeps a `set` above its tombstone, and comes back once every one of its fields is above it: a full re-create
///   or an Undo of Forget. A single later edit is kept but leaves it deleted (`SyncLog.deleted`).
/// - A change id already in the log is skipped, so applying a batch twice changes nothing.
///
/// Every new change is recorded in the log, the ones that lost too, so the node's vector moves past them and no peer sends them again.
/// The hybrid clock receives the highest new version, so the next local change orders after every change this node has seen.
package enum SyncMerge {
    /// A row of `sync_versions`: a field of a record, a record's tombstone (empty `field`), or an appended entry (type `<type>.<field>`,
    /// the entry id, field `entry`).
    package struct Key: Hashable, Sendable, CustomStringConvertible {
        package let type: String
        package let id: String
        package let field: String

        package init(_ type: String, _ id: String, _ field: String) {
            self.type = type
            self.id = id
            self.field = field
        }

        package static func tombstone(_ type: String, _ id: String) -> Key { Key(type, id, "") }

        package static func entry(_ type: String, _ field: String, _ entry: String) -> Key { Key("\(type).\(field)", entry, "entry") }

        package var description: String { "\(type)/\(id)/\(field)" }
    }

    /// The stored version and value of a key.
    package struct Stored: Equatable, Sendable {
        package let version: FieldVersion
        package let value: String

        package init(_ version: FieldVersion, _ value: String) {
            self.version = version
            self.value = value
        }
    }

    /// A record a merge changed: its type and id.
    package struct Record: Hashable, Sendable {
        package let type: String
        package let id: String

        package init(_ type: String, _ id: String) {
            self.type = type
            self.id = id
        }
    }

    /// What the log holds before a batch: the ids of the batch's changes it already has, the stored rows of every key the batch reads
    /// (`keys(_:)`), and the clock.
    package struct State: Sendable {
        package var known: Set<String>
        package var versions: [Key: Stored]
        package var clock: HybridClock

        package init(known: Set<String> = [], versions: [Key: Stored] = [:], clock: HybridClock) {
            self.known = known
            self.versions = versions
            self.clock = clock
        }
    }

    package struct Outcome: Sendable {
        /// The changes new to this log, in batch order. Each one goes into `sync_changes`.
        package var recorded: [Change] = []
        /// The new changes that won, in batch order.
        package var applied: [Change] = []
        /// The `sync_versions` rows to write, each at its final version.
        package var writes: [Key: Stored] = [:]
        /// The records whose rows changed, in the order the batch first touched them. A claim appended to a page touches the page and
        /// the claim.
        package var records: [Record] = []
        /// The clock after it received the batch.
        package var clock: HybridClock

        package init(clock: HybridClock) { self.clock = clock }
    }

    // MARK: Merge

    /// The keys whose stored rows `merge` reads for `change`.
    package static func keys(_ change: Change) -> [Key] {
        // The tombstone, and the fields that decide whether a revivable record is deleted.
        func record(_ type: String, _ id: String) -> [Key] {
            [.tombstone(type, id)] + (SyncLog.revivable[type] ?? []).map { Key(type, id, $0) }
        }
        switch change.op {
        case .delete:
            return [.tombstone(change.recordType, change.recordID)]
        case .set:
            return record(change.recordType, change.recordID) + [Key(change.recordType, change.recordID, change.field)]
        case .append:
            guard let entry = change.entry else { return [] }
            var keys = record(change.recordType, change.recordID) + [.entry(change.recordType, change.field, entry)]
            if let linked = SyncLog.entryRecords["\(change.recordType).\(change.field)"] {
                keys += record(linked.type, entry) + linked.fields.map { Key(linked.type, entry, $0) }
            }
            return keys
        }
    }

    /// Merges `batch` into `state`. `wallMs` is the wall clock now, in milliseconds, for the clock's receive.
    package static func merge(_ batch: [Change], into state: State, wallMs: Int64) -> Outcome {
        var known = state.known
        var versions = state.versions
        var outcome = Outcome(clock: state.clock)
        var records = Set<Record>()
        var highest: FieldVersion?

        func newer(_ key: Key, _ version: FieldVersion) -> Bool { versions[key].map { $0.version < version } ?? true }
        func deleted(_ type: String, _ id: String) -> Bool {
            SyncLog.deleted(type, tombstone: versions[.tombstone(type, id)]?.version) { versions[Key(type, id, $0)]?.version }
        }
        func write(_ key: Key, _ version: FieldVersion, _ value: String) {
            versions[key] = Stored(version, value)
            outcome.writes[key] = Stored(version, value)
        }
        func touch(_ record: Record) {
            if records.insert(record).inserted { outcome.records.append(record) }
        }

        for change in batch {
            guard known.insert(change.id).inserted else { continue }
            outcome.recorded.append(change)
            highest = max(highest ?? change.version, change.version)
            let type = change.recordType, id = change.recordID
            switch change.op {
            case .delete:
                let key = Key.tombstone(type, id)
                guard newer(key, change.version) else { continue }
                write(key, change.version, "null")
            case .set:
                let key = Key(type, id, change.field)
                guard newer(key, change.version) else { continue }
                // Above a revivable record's tombstone, a field is kept: with the record's other fields it can make a full re-create.
                if let tombstone = versions[.tombstone(type, id)]?.version,
                   SyncLog.revivable[type] == nil || change.version <= tombstone { continue }
                write(key, change.version, change.value)
            case .append:
                guard let entry = change.entry, !deleted(type, id) else { continue }
                let linked = SyncLog.entryRecords["\(type).\(change.field)"]
                if let linked, deleted(linked.type, entry) { continue }
                let key = Key.entry(type, change.field, entry)
                guard newer(key, change.version) else { continue }
                write(key, change.version, change.value)
                if let linked {
                    // The entry is a record of its own: its fields take their value from the append, unless a later `set` changed them.
                    let object = SyncLog.object(change.value)
                    for field in linked.fields where newer(Key(linked.type, entry, field), change.version) {
                        write(Key(linked.type, entry, field), change.version, object[field].map(SyncLog.json(any:)) ?? "null")
                    }
                    touch(Record(type, id))
                    touch(Record(linked.type, entry))
                }
            }
            outcome.applied.append(change)
            touch(Record(type, id))
        }
        if let highest { _ = outcome.clock.receive(highest, wallMs: wallMs) }
        return outcome
    }
}

// MARK: Log

extension SyncLog {
    /// An appended entry that is a record of its own, with fields a later `set` changes and a tombstone a `delete` writes: a memory claim,
    /// appended to its page under its ref.
    package struct EntryRecord: Sendable {
        package let type: String
        /// The fields of the entry's value that the record keeps.
        package let fields: [String]
    }

    /// The entry records, by `<type>.<field>` of the list they are appended to.
    package static let entryRecords: [String: EntryRecord] = [
        "\(memoryEntity).claims": EntryRecord(type: memoryClaim, fields: ["entity", "date", "sources", "pinned"]),
    ]

    /// Merges a batch of changes from other nodes into this node's log, inside the caller's `Database.write`: records the new changes in
    /// `sync_changes` under their own node and sequence, writes the winning values to `sync_versions`, and saves the clock. The caller
    /// writes `Outcome.records` into its own tables. A change whose id is not `<node_id>:<sequence>` is skipped. Nil when the database
    /// has no change log.
    ///
    /// `replay` merges changes the log already holds as if they were new, for rows that reached `sync_changes` without being merged.
    /// Merging a change twice writes no version or table row the first merge did not, so a replay of rows that were merged changes
    /// nothing but the clock, which receives them again.
    package static func merge(_ db: Database.Connection, _ batch: [Change], now: Date = Date(), replay: Bool = false) throws -> SyncMerge.Outcome? {
        guard let row = (try? db.rows("SELECT node_id, version, sequence FROM sync_clock WHERE id = 1"))?.first,
              let node = row[0] as? String else { return nil }
        let clock = HybridClock(node: node, last: (row[1] as? String).flatMap(FieldVersion.init))
        let batch = batch.filter { !$0.nodeID.isEmpty && $0.sequence != nil }

        var state = SyncMerge.State(clock: clock)
        for chunk in replay ? [] : stride(from: 0, to: batch.count, by: 500).map({ Array(batch[$0..<min($0 + 500, batch.count)]) }) {
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            for row in try db.rows("SELECT id FROM sync_changes WHERE id IN (\(marks))", chunk.map(\.id)) {
                if let id = row[0] as? String { state.known.insert(id) }
            }
        }
        for key in Set(batch.filter { !state.known.contains($0.id) }.flatMap(SyncMerge.keys)) {
            let stored = try db.rows("SELECT version, value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ?",
                                     [key.type, key.id, key.field]).first
            guard let stored, let version = (stored[0] as? String).flatMap(FieldVersion.init), let value = stored[1] as? String else { continue }
            state.versions[key] = SyncMerge.Stored(version, value)
        }

        let outcome = SyncMerge.merge(batch, into: state, wallMs: Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
        var ownSequence: Int64 = 0
        for change in outcome.recorded {
            guard let sequence = change.sequence else { continue }
            if change.nodeID == node { ownSequence = max(ownSequence, sequence) }
            try db.execute("""
                INSERT\(replay ? " OR IGNORE" : "") INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [change.id, change.nodeID, sequence, change.recordType, change.recordID, change.field, change.op.rawValue, change.entry,
                      change.value, change.version.description, change.agentID, Double(change.version.wallMs) / 1000])
        }
        for (key, stored) in outcome.writes {
            try db.execute("""
                INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(record_type, record_id, field) DO UPDATE SET version = excluded.version, value = excluded.value
                """, [key.type, key.id, key.field, stored.version.description, stored.value])
        }
        guard !outcome.recorded.isEmpty else { return outcome }
        // A change of this node that the log lost (a restored database) comes back with its sequence, and the next local change must
        // not reuse it.
        try db.execute("UPDATE sync_clock SET version = ?, sequence = MAX(sequence, ?) WHERE id = 1",
                       [outcome.clock.last?.description, ownSequence])
        return outcome
    }

    // MARK: Values

    /// The stored value of a field as a column value: a string, an `Int64` for a whole number, a `Double`, or nil for `null`. A JSON
    /// object or array stays as its text.
    package static func value(_ json: String) -> Database.Value {
        // Numbers are read by Swift, not `JSONSerialization`: on Linux it parses many timestamps a digit off, so the value would no
        // longer match its logged text and the next local write would log it again.
        if let number = Int64(json) { return number }
        if let number = Double(json), number.isFinite { return number }
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        switch parsed {
        case is NSNull: return nil
        case let text as String: return text
        case let number as NSNumber: return number.doubleValue
        default: return json
        }
    }

    /// A JSON object's members, empty for any other text.
    package static func object(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// A value from `object` as JSON text, the way `json(_:)` writes a column value.
    package static func json(any value: Any) -> String {
        switch value {
        case is NSNull: return "null"
        case let text as String: return json(text)
        case let number as NSNumber:
            let double = number.doubleValue
            if double.rounded() == double, abs(double) < 9e15 { return String(number.int64Value) }
            return json(double)
        default:
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "null" }
            return String(data: data, encoding: .utf8) ?? "null"
        }
    }
}
