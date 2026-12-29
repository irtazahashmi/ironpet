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
///   (`SyncLog.revivable`) keeps every `set` and `append`, so its log is the same whichever order changes arrive in, and comes back
///   once every one of its fields is above its tombstone: a full re-create or an Undo of Forget. A single later edit leaves it deleted
///   (`SyncLog.deleted`).
/// - A chat session is deleted only by the device that owns it (decision 8 of sync step 4). A delete of a `chat_thread` from another
///   node is recorded and dropped, so the session stays on every device and its owner's later messages still arrive.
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
    /// (`keys(_:)`), what it knows of the owner of each chat session the batch deletes, and the clock.
    package struct State: Sendable {
        package var known: Set<String>
        package var versions: [Key: Stored]
        /// The owner of each chat session a delete in the batch names, as the log knew it (`SyncLog.chatOwnerHint`).
        package var chatOwners: [String: ChatOwnerHint]
        package var clock: HybridClock

        package init(known: Set<String> = [], versions: [Key: Stored] = [:], chatOwners: [String: ChatOwnerHint] = [:], clock: HybridClock) {
            self.known = known
            self.versions = versions
            self.chatOwners = chatOwners
            self.clock = clock
        }
    }

    /// What tells the node that runs a chat session: its `owner` field, logged since sync step 4, or else the node of its earliest
    /// change, which made it.
    package struct ChatOwnerHint: Equatable, Sendable {
        package var owner: String?
        package var first: (version: FieldVersion, node: String)?

        package init(owner: String? = nil, first: (version: FieldVersion, node: String)? = nil) {
            self.owner = owner
            self.first = first
        }

        package static func == (lhs: ChatOwnerHint, rhs: ChatOwnerHint) -> Bool {
            lhs.owner == rhs.owner && lhs.first?.version == rhs.first?.version && lhs.first?.node == rhs.first?.node
        }

        /// Adds what `change` tells.
        /// A delete tells nothing: a page is ordered by node, so another device's delete can come a page before the changes that
        /// made the session, and would pass as its owner's. The owner's own changes come in sequence order, so the change that made
        /// the session is never later than the owner's delete.
        mutating func see(_ change: Change) {
            guard change.op != .delete else { return }
            if owner == nil, change.op == .set, change.field == "owner", let named = SyncLog.value(change.value) as? String { owner = named }
            if first.map({ change.version < $0.version }) ?? true { first = (change.version, change.nodeID) }
        }

        package var node: String? { owner ?? first?.node }
    }

    /// A `set` that lost against a value this node wrote while apart from the node that made the set.
    package struct LostEdit: Hashable, Sendable {
        package let record: Record
        package let field: String
        /// The lost value, as the log stores it (JSON text).
        package let value: String
        /// The node that made the lost set.
        package let node: String
        package let version: FieldVersion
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
        /// The records of the batch's new changes that this log had no field of before, and the ones it had (#796). They feed the
        /// pairing summary. A record deleted by the batch is in neither.
        package var created: [Record] = []
        package var joined: [Record] = []
        /// The sets of a task's title or description that lost against a different value this node wrote itself, in batch order. The
        /// apply step of each device keeps their text (`SyncLog.traceLostEdits`).
        package var lost: [LostEdit] = []
        /// The clock after it received the batch.
        package var clock: HybridClock

        package init(clock: HybridClock) { self.clock = clock }
    }

    // MARK: Merge

    /// The keys whose stored rows `merge` reads for `change`.
    package static func keys(_ change: Change) -> [Key] {
        switch change.op {
        case .delete:
            return [.tombstone(change.recordType, change.recordID)]
        case .set:
            return [.tombstone(change.recordType, change.recordID), Key(change.recordType, change.recordID, change.field)]
        case .append:
            guard let entry = change.entry else { return [] }
            var keys: [Key] = [.tombstone(change.recordType, change.recordID), .entry(change.recordType, change.field, entry)]
            if let linked = SyncLog.entryRecords["\(change.recordType).\(change.field)"] {
                keys.append(.tombstone(linked.type, entry))
                keys += linked.fields.map { Key(linked.type, entry, $0) }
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
        // The batch is ordered by node, not by time, so each deleted session's owner is settled from all of it before any change.
        var chatOwners = state.chatOwners
        let deleted = Set(batch.filter { $0.recordType == SyncLog.chatThread && $0.op == .delete }.map(\.recordID))
        for change in batch where change.recordType == SyncLog.chatThread && deleted.contains(change.recordID) {
            chatOwners[change.recordID, default: ChatOwnerHint()].see(change)
        }

        func newer(_ key: Key, _ version: FieldVersion) -> Bool { versions[key].map { $0.version < version } ?? true }
        /// A record whose delete is final drops every change once it has a tombstone. A revivable one keeps them all.
        func final(_ type: String, _ id: String) -> Bool { SyncLog.revivable[type] == nil && versions[.tombstone(type, id)] != nil }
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
                if type == SyncLog.chatThread, chatOwners[id]?.node != change.nodeID { continue }
                guard newer(key, change.version) else { continue }
                write(key, change.version, "null")
            case .set:
                let key = Key(type, id, change.field)
                guard !final(type, id) else { continue }
                guard newer(key, change.version) else {
                    // A lost write of a field that combines every device's value still changes the page.
                    if SyncLog.unions(type, id, change.field) { touch(Record(type, id)) }
                    // The newer value is this node's own, written without this change: the two were made while apart.
                    if SyncLog.tracedFields[type]?.contains(change.field) == true, let stored = versions[key],
                       stored.version.node == state.clock.node, change.nodeID != state.clock.node, stored.value != change.value {
                        // Several lost sets of one field are the other device's steps. Only its last one is the text that lost.
                        let edit = LostEdit(record: Record(type, id), field: change.field, value: change.value, node: change.nodeID,
                                            version: change.version)
                        if let at = outcome.lost.firstIndex(where: { $0.record == edit.record && $0.field == edit.field }) {
                            if outcome.lost[at].version < edit.version { outcome.lost[at] = edit }
                        } else {
                            outcome.lost.append(edit)
                        }
                    }
                    continue
                }
                write(key, change.version, change.value)
            case .append:
                guard let entry = change.entry, !final(type, id) else { continue }
                let linked = SyncLog.entryRecords["\(type).\(change.field)"]
                if let linked, final(linked.type, entry) { continue }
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
        "\(memoryEntity).claims": EntryRecord(type: memoryClaim, fields: ["entity", "date", "sources", "pinned", "work"]),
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

        for id in Set(batch.filter { $0.recordType == chatThread && $0.op == .delete && !state.known.contains($0.id) }.map(\.recordID)) {
            state.chatOwners[id] = try chatOwnerHint(db, id)
        }

        var outcome = SyncMerge.merge(batch, into: state, wallMs: Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
        if !replay { try classify(db, batch.filter { !state.known.contains($0.id) }, &outcome) }
        var ownSequence: Int64 = 0
        for change in outcome.recorded {
            guard let sequence = change.sequence else { continue }
            if change.nodeID == node { ownSequence = max(ownSequence, sequence) }
            try db.execute("""
                INSERT\(replay ? " OR IGNORE" : "") INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [change.id, change.nodeID, sequence, change.recordType, change.recordID, change.field, change.op.rawValue, change.entry,
                      try db.sealed(change.recordType, change.field, change.value), change.version.description, change.agentID,
                      Double(change.version.wallMs) / 1000])
        }
        for (key, stored) in outcome.writes {
            try db.execute("""
                INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(record_type, record_id, field) DO UPDATE SET version = excluded.version, value = excluded.value
                """, [key.type, key.id, key.field, stored.version.description, try db.sealed(key.type, key.field, stored.value)])
        }
        guard !outcome.recorded.isEmpty else { return outcome }
        // A pet state is replaced as a whole, and a mood changes often: keep the latest change of each field, not every one a Mac sent.
        if outcome.recorded.contains(where: { $0.recordType == petState }) { try pruneSuperseded(db, petState) }
        // A change of this node that the log lost (a restored database) comes back with its sequence, and the next local change must
        // not reuse it.
        try db.execute("UPDATE sync_clock SET version = ?, sequence = MAX(sequence, ?) WHERE id = 1",
                       [outcome.clock.last?.description, ownSequence])
        // Voices are kept in an encrypted file, not in a table, so the merge writes them here, after the clock: a voice two devices
        // named the same is merged into one, and that is logged as this node's change.
        if !replay { try db.voices?.apply(db, outcome.records.filter { $0.type == voice }.map(\.id)) }
        // The word list is a table, written from the merged field of each term the batch touched.
        if !replay { try WordTerms.apply(db, outcome.records.filter { $0.type == wordTerm }.map(\.id)) }
        return outcome
    }

    /// Sorts the records of the new changes into the ones this log had nothing of before the merge wrote (`created`) and the ones it had
    /// from another device (`joined`). A record the sending device already sent changes of, in an earlier batch of the same sync, is
    /// neither: it is the rest of a record counted then. Run before the merge's rows are written.
    private static func classify(_ db: Database.Connection, _ fresh: [Change], _ outcome: inout SyncMerge.Outcome) throws {
        var senders: [SyncMerge.Record: Set<String>] = [:]
        var order: [SyncMerge.Record] = []
        for change in fresh {
            let record = SyncMerge.Record(change.recordType, change.recordID)
            if senders[record] == nil { order.append(record) }
            senders[record, default: []].insert(change.nodeID)
        }
        let deleted = Set(outcome.writes.keys.filter { $0.field.isEmpty }.map { SyncMerge.Record($0.type, $0.id) })
        let touched = Set(outcome.records)
        for record in order where !deleted.contains(record) {
            let nodes = Set(try db.rows("SELECT DISTINCT node_id FROM sync_changes WHERE record_type = ? AND record_id = ?", [record.type, record.id])
                .compactMap { $0.first as? String })
            if !nodes.isEmpty {
                if nodes.isDisjoint(with: senders[record] ?? []) { outcome.joined.append(record) }
                continue
            }
            let hadFields = try !db.rows("SELECT 1 FROM sync_versions WHERE record_type = ? AND record_id = ? LIMIT 1", [record.type, record.id]).isEmpty
            if hadFields { outcome.joined.append(record) } else if touched.contains(record) { outcome.created.append(record) }
        }
    }

    /// What the log knows of the owner of the chat session `id`: its `owner` field and its earliest change.
    package static func chatOwnerHint(_ db: Database.Connection, _ id: String) throws -> SyncMerge.ChatOwnerHint {
        var hint = SyncMerge.ChatOwnerHint()
        let owner = try db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'owner'", [chatThread, id])
        hint.owner = (owner.first?[0] as? String).map(value) as? String
        // Versions are zero-padded text, so the smallest string is the earliest version.
        let first = try db.rows("SELECT version, node_id FROM sync_changes WHERE record_type = ? AND record_id = ? AND op <> 'delete' ORDER BY version LIMIT 1", [chatThread, id])
        if let row = first.first, let version = (row[0] as? String).flatMap(FieldVersion.init), let node = row[1] as? String {
            hint.first = (version, node)
        }
        return hint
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

// MARK: Lost edits

extension SyncLog {
    /// The fields whose lost edit stays visible: an inbox task's title and description (the `notes` column).
    package static let tracedFields: [String: Set<String>] = [inboxItem: ["title", "notes"]]

    /// Keeps the text of each lost edit in the task's description, as a last paragraph "Changed on <device> while apart: <text>". The
    /// paragraph is an ordinary new `set` of the description on this node, so it syncs like a user edit and every device ends with
    /// the same task. A description that already holds the paragraph, a deleted task and an empty lost text are left alone. Run after
    /// `merge` and before the tables are written, inside the same `Database.write`. Adds the records it changed to `outcome.records`.
    package static func traceLostEdits(_ db: Database.Connection, _ outcome: inout SyncMerge.Outcome, now: Date = Date()) throws {
        guard !outcome.lost.isEmpty else { return }
        let names = Dictionary(try devices(db).map { ($0.node, $0.name) }, uniquingKeysWith: { first, _ in first })
        for lost in outcome.lost {
            guard lost.record.type == inboxItem, let text = (value(lost.value) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            let rows = try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field IN ('', 'notes')",
                                   [inboxItem, lost.record.id])
            guard !rows.contains(where: { ($0[0] as? String) == "" }) else { continue }
            let notes = rows.first(where: { ($0[0] as? String) == "notes" }).flatMap { ($0[1] as? String).map(value) as? String } ?? ""
            let paragraph = "Changed on \(names[lost.node] ?? "another device") while apart: \(text)"
            guard notes != paragraph, !notes.hasSuffix("\n\n" + paragraph), !notes.contains("\n\n" + paragraph + "\n\n") else { continue }
            let traced = notes.isEmpty ? paragraph : notes + "\n\n" + paragraph
            try log(db, Snapshot(type: inboxItem, id: lost.record.id, fields: [("notes", traced)]), agent: nil, now: now)
            if !outcome.records.contains(lost.record) { outcome.records.append(lost.record) }
        }
    }
}
