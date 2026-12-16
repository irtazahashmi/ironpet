import Foundation

/// The device-independent half of the change log: the record types, the tables, and the writer that turns a record's fields and entries
/// into `set`, `append` and `delete` changes with versions from this node's hybrid logical clock. The Mac (`IronPetCore`, which adds the
/// triggers and the readers of its own tables) and the standalone iPhone (`StandaloneDatabase`) write the same rows through it, so step 2
/// of sync can exchange either log.
package enum SyncLog {
    // MARK: Record types

    package static let inboxItem = "inbox_item"
    package static let notification = "notification"
    package static let agent = "agent"
    package static let memoryEntity = "memory_entity"
    package static let memoryClaim = "memory_claim"
    package static let memoryLink = "memory_link"
    /// A chat thread. Its messages are entries of `items`, under their own ids. Its `owner` field is the node that runs it; a thread
    /// logged before sync step 4 has none, and belongs to the node of its first change.
    package static let chatThread = "chat_thread"
    /// The chats open on a device, under the device's node id: one field per agent, whose value is the id of the open thread, or
    /// `null` when the agent's chat is empty. Only that device logs its record.
    package static let chatCurrent = "chat_current"
    /// A device that runs chat sessions, under its node id: its `name` and `kind` (`mac` or `phone`), so every device labels its
    /// sessions with its name, also a device that is not paired with it. Only that device logs its record.
    package static let device = "device"
    /// A meeting, by its `meeting_` ref on the Mac and by its recording id on the phone. Its text files are fields; the audio is never logged.
    package static let meeting = "meeting"
    /// This node's screen. Each capture's text is an entry of `captures`, under the capture's `screen_` ref.
    package static let screen = "screen"
    /// An automation, by its id. Its runs are entries of `runs` (under their `run_` refs) and its log lines entries of `logs`.
    package static let automation = "automation"
    /// A dashboard, by its folder name. Its manifest fields, `script` (main.js) and `storage` (storage.json) are fields.
    package static let dashboard = "dashboard"
    /// A memory page of the standalone phone before migration 616, with `title` and `body` fields. The Mac has no such record, and the
    /// phone now logs its memory as `memory_entity` and `memory_claim`; 616 logs a delete for each `memory_page` it moved.
    package static let memoryPage = "memory_page"
    /// A named speaker voice, by its id. Its `centroid` is a voiceprint, so the log keeps it sealed (`SyncSeal`). A delete is final.
    package static let voice = "voice"
    package static let voiceCentroid = "centroid"
    /// A word list term, by its lower-cased spelling. Its one field, `value`, holds the term, its misheard forms, its source and its time
    /// as JSON text, sealed in the log (`SyncSeal`), so the newest write wins for the whole term. A deleted term can be added again.
    package static let wordTerm = "word_term"
    /// A setting every device shares, by its group (`meetings`). Each setting is a field that holds its value, so the newest edit wins on
    /// every device. Only settings listed in `KeepRecordings` and its siblings are logged here.
    package static let settings = "settings"
    /// The pet every Mac shows, under the id `pet`: its `name` and `sprite` (null is the bundled Ghost). A Mac logs it when the user
    /// changes the pet in Settings, and every Mac takes the newest value of each field.
    package static let pet = "pet"

    // MARK: Deletes

    /// The memory records a full re-create brings back after a delete, with the fields a re-create sets: a page made again under the
    /// same id (`me`, `person:<name>`), a link seen again, a claim an Undo of Forget makes valid again. Every other record's delete is
    /// final.
    package static let revivable: [String: [String]] = [
        memoryEntity: ["type", "name", "aliases", "identifiers", "mentions", "ref", "sources"],
        memoryClaim: ["entity", "date", "sources", "pinned"],
        memoryLink: ["first_seen", "last_seen", "count", "sources"],
        wordTerm: ["value"],
        // A session id comes back when a finished session is asked about again, so its delete is not final.
        codingSession: codingSessionFields,
        // An automation raises an alert again under the same id after it was dismissed.
        alert: alertFields,
    ]

    /// Whether a record with this tombstone is deleted, given the stored version of each of its fields. A record with no tombstone is
    /// not. A revivable record is deleted until every one of its fields has a version above the tombstone, so a single edit from a
    /// node that had not seen the delete does not bring it back, and a full re-create does, in whichever order the two arrive.
    package static func deleted(_ type: String, tombstone: FieldVersion?, field: (String) -> FieldVersion?) -> Bool {
        guard let tombstone else { return false }
        guard let fields = revivable[type] else { return true }
        return !fields.allSatisfy { field($0).map { $0 > tombstone } ?? false }
    }

    // MARK: Schema

    /// The change log tables in their current shape, for a database that starts with them (the phone's). The Mac's `ironpet.db` reached
    /// the same shape through migrations 609 and 611. `sync_clock` takes its node id from `node_identity`, so that table must exist first.
    package static let schema = """
        CREATE TABLE sync_changes(id TEXT NOT NULL UNIQUE, node_id TEXT NOT NULL, sequence INTEGER NOT NULL, record_type TEXT NOT NULL,
                                  record_id TEXT NOT NULL, field TEXT NOT NULL, op TEXT NOT NULL, entry TEXT, value TEXT NOT NULL,
                                  version TEXT NOT NULL, agent_id TEXT, at REAL NOT NULL, UNIQUE(node_id, sequence));
        CREATE INDEX sync_changes_by_record ON sync_changes(record_type, record_id);
        CREATE TABLE sync_versions(record_type TEXT NOT NULL, record_id TEXT NOT NULL, field TEXT NOT NULL, version TEXT NOT NULL,
                                   value TEXT NOT NULL, PRIMARY KEY(record_type, record_id, field)) WITHOUT ROWID;
        CREATE TABLE sync_clock(id INTEGER PRIMARY KEY CHECK (id = 1), node_id TEXT NOT NULL, version TEXT, sequence INTEGER NOT NULL) WITHOUT ROWID;
        INSERT INTO sync_clock(id, node_id, version, sequence) SELECT 1, node_id, NULL, 0 FROM node_identity WHERE id = 1;
        """

    // MARK: Recording

    /// Logs a record kept in a file as it is now: a `set` for each field that differs from the logged value, and an `append` for each
    /// entry not logged yet or whose value changed. `agent` nil is the user, by a hand edit or in the app: the changes carry a null agent
    /// id. Call it inside a `Database.write`. Does nothing when the database has no change log.
    package static func log(_ db: Database.Connection, _ record: Snapshot, agent: AgentID?, now: Date = Date()) throws {
        guard var log = try SyncLogWriter(db, now: now) else { return }
        try log.snapshot(record, agent: agent)
    }

    /// Logs the delete of a record kept in a file, with a tombstone above every field version. `agent` nil is the user. Does nothing for
    /// a record that was never logged, or when the database has no change log.
    package static func logDelete(_ db: Database.Connection, _ type: String, _ id: String, agent: AgentID?, now: Date = Date()) throws {
        guard var log = try SyncLogWriter(db, now: now) else { return }
        try log.deleteRecord(type, id, agent: agent)
    }

    /// One record of a file, as `log` takes it. `entries` are the entries of its list fields, each under an id that never changes.
    package struct Snapshot {
        package var type: String
        package var id: String
        package var fields: [(String, Database.Value)]
        package var entries: [(field: String, entry: String, value: String)]

        package init(type: String, id: String, fields: [(String, Database.Value)], entries: [(field: String, entry: String, value: String)] = []) {
            self.type = type
            self.id = id
            self.fields = fields
            self.entries = entries
        }
    }

    // MARK: Reading

    /// The changes in log order. For tests and for the peer sync that will read them.
    package static func changes(_ db: Database.Connection, after sequence: Int64 = 0) throws -> [Change] {
        try db.rows("""
            SELECT \(changeColumns) FROM sync_changes
            WHERE sequence > ? ORDER BY sequence
            """, [sequence]).compactMap { try change($0, db: db) }
    }

    /// The columns `change(_:)` reads, in its order.
    package static let changeColumns = "id, record_type, record_id, field, op, entry, value, version, node_id, agent_id"

    /// A `sync_changes` row selected with `changeColumns`. Nil for a row that does not read back. A sealed value is opened with the key
    /// of `db`, and throws `SyncSeal.Unavailable` when it cannot be, so a page is never sent with a voiceprint missing.
    package static func change(_ row: [Database.Value], db: Database.Connection? = nil) throws -> Change? {
        guard let id = row[0] as? String, let type = row[1] as? String, let record = row[2] as? String, let field = row[3] as? String,
              let op = (row[4] as? String).flatMap(Change.Op.init(rawValue:)), let value = row[6] as? String,
              let version = (row[7] as? String).flatMap(FieldVersion.init), let node = row[8] as? String
        else { return nil }
        let plain = try db?.opened(type, field, value) ?? value
        return Change(id: id, recordType: type, recordID: record, field: field, op: op, entry: row[5] as? String, value: plain,
                      version: version, nodeID: node, agentID: row[9] as? String)
    }

    /// The current version of a field, or of the tombstone when `field` is empty.
    package static func version(_ db: Database.Connection, _ type: String, _ id: String, _ field: String) throws -> FieldVersion? {
        (try db.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ?", [type, id, field])
            .first?.first as? String).flatMap(FieldVersion.init)
    }

    /// The id the log uses for an agent. `agent_default` exists on every install, so the log names it after this node.
    package static func agentRecordID(_ id: String, node: String) -> String {
        id == AgentID.default.rawValue ? "\(node)/\(id)" : id
    }

    // MARK: Values

    /// A field value that is JSON text already, such as an automation's trigger. `json` logs it as it is.
    package struct JSONText {
        package let text: String

        package init(_ text: String) { self.text = text }
    }

    /// A column value as JSON text: a string, a number, `null`, or the text of a `JSONText`.
    package static func json(_ value: Database.Value) -> String {
        switch value {
        case let v as JSONText: return v.text
        case let v as String: return encode([v])
        case let v as Int64: return String(v)
        case let v as Int: return String(v)
        case let v as Double: return encode([v])
        default: return "null"
        }
    }

    /// An object as JSON text, keys sorted.
    package static func json(_ object: [String: Database.Value]) -> String {
        let clean = object.mapValues { value -> Any in
            switch value {
            case let v as String: return v
            case let v as Int64: return v
            case let v as Int: return v
            case let v as Double: return v
            default: return NSNull()
            }
        }
        return (try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// One value in an array, without the brackets, so a lone string or number encodes on every Foundation.
    private static func encode(_ array: [Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: array), var text = String(data: data, encoding: .utf8) else { return "null" }
        text.removeFirst()
        text.removeLast()
        return text
    }
}

// MARK: Writer

/// One run of the log: the clock and the sequence, read at the start and saved at the end, inside the caller's transaction. The Mac's
/// `SyncLog.record` extends it with a reader per table.
package struct SyncLogWriter {
    package let db: Database.Connection
    package let node: String
    package var clock: HybridClock
    package var sequence: Int64
    package let wallMs: Int64
    package let at: Double
    /// The agent of this run. Nil during the backfill, where each row names its own agent or falls back to `agent_default`.
    package var agent: AgentID?
    /// The user made this run's changes by editing a file by hand: they carry a null agent id.
    package var byUser = false

    /// Nil when the database has no change log.
    package init?(_ db: Database.Connection, now: Date) throws {
        guard let row = (try? db.rows("SELECT node_id, version, sequence FROM sync_clock WHERE id = 1"))?.first,
              let node = row[0] as? String else { return nil }
        self.db = db
        self.node = node
        clock = HybridClock(node: node, last: (row[1] as? String).flatMap(FieldVersion.init))
        sequence = row[2] as? Int64 ?? 0
        wallMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        at = now.timeIntervalSince1970
    }

    package func save() throws {
        try db.execute("UPDATE sync_clock SET version = ?, sequence = ? WHERE id = 1", [clock.last?.description, sequence])
    }

    /// Logs a record kept in a file. Its entries can be logged again under the same id: a reply saved while it streamed is replaced.
    package mutating func snapshot(_ record: SyncLog.Snapshot, agent: AgentID?) throws {
        self.agent = agent
        byUser = agent == nil
        try set(record.type, record.id, record.fields, rowAgent: nil)
        for entry in record.entries {
            try append(record.type, record.id, field: entry.field, entry: entry.entry, value: entry.value, replaceable: true, rowAgent: nil)
        }
        try save()
    }

    package mutating func deleteRecord(_ type: String, _ id: String, agent: AgentID?) throws {
        self.agent = agent
        byUser = agent == nil
        try delete(type, id)
        try save()
    }

    // MARK: Operations

    /// Logs a `set` for each field whose value differs from the stored one. A record that is deleted, or that was never logged, gets
    /// every field.
    package mutating func set(_ type: String, _ id: String, _ fields: [(String, Database.Value)], rowAgent: String?) throws {
        let stored = Dictionary(try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id])
            .compactMap { row -> (String, (value: String, version: String))? in
                guard let field = row[0] as? String, let value = row[1] as? String, let version = row[2] as? String else { return nil }
                return (field, (value, version))
            }, uniquingKeysWith: { a, _ in a })
        // Deleted while the tombstone is newer than every field. A revivable record stays deleted until every field is above the
        // tombstone, since a merge keeps a single edit that arrived after the delete.
        let deleted = SyncLog.revivable[type] != nil
            ? SyncLog.deleted(type, tombstone: stored[""].flatMap { FieldVersion($0.version) }) { stored[$0].flatMap { FieldVersion($0.version) } }
            : stored[""].map { tombstone in stored.allSatisfy { $0.key.isEmpty || $0.value.version < tombstone.version } } ?? false
        for (field, value) in fields {
            let text = SyncLog.json(value)
            let sealed = try db.sealed(type, field, text)
            guard deleted || stored[field]?.value != sealed else { continue }
            let version = try log(.set, type, id, field: field, entry: nil, value: text, rowAgent: rowAgent)
            try store(type, id, field, version, text)
        }
    }

    /// Logs an entry of a list field once. A `replaceable` entry (a source whose page changed) is logged again under the same entry id
    /// when its value changes. The field versions of the record do not change.
    package mutating func append(_ type: String, _ id: String, field: String, entry: String, value: String, replaceable: Bool, rowAgent: String?) throws {
        let entryType = "\(type).\(field)"
        let stored = try db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'entry'", [entryType, entry]).first?.first as? String
        guard stored == nil || (replaceable && stored != value) else { return }
        let version = try log(.append, type, id, field: field, entry: entry, value: value, rowAgent: rowAgent)
        try store(entryType, entry, "entry", version, value)
    }

    /// Logs a delete and keeps a tombstone above every field version of the record. Nothing happens for a record that was never logged
    /// or that is already deleted.
    package mutating func delete(_ type: String, _ id: String) throws {
        let versions = try db.rows("SELECT field, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id])
            .compactMap { row -> (String, FieldVersion)? in
                guard let field = row[0] as? String, let version = (row[1] as? String).flatMap(FieldVersion.init) else { return nil }
                return (field, version)
            }
        guard !versions.isEmpty else { return }
        let fieldMax = versions.filter { !$0.0.isEmpty }.map(\.1).max()
        let tombstone = versions.first(where: { $0.0.isEmpty })?.1
        if let tombstone, fieldMax.map({ $0 < tombstone }) ?? true { return }
        if SyncLog.revivable[type] != nil, SyncLog.deleted(type, tombstone: tombstone, field: { field in versions.first { $0.0 == field }?.1 }) {
            return
        }
        let version = try log(.delete, type, id, field: "", entry: nil, value: "null", rowAgent: nil, after: fieldMax)
        try store(type, id, "", version, "null")
    }

    package func store(_ type: String, _ id: String, _ field: String, _ version: FieldVersion, _ value: String) throws {
        try db.execute("""
            INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(record_type, record_id, field) DO UPDATE SET version = excluded.version, value = excluded.value
            """, [type, id, field, version.description, try db.sealed(type, field, value)])
    }

    @discardableResult
    package mutating func log(_ op: Change.Op, _ type: String, _ id: String, field: String, entry: String?, value: String, rowAgent: String?,
                              after seen: FieldVersion? = nil) throws -> FieldVersion {
        let version = seen.map { clock.receive($0, wallMs: wallMs) } ?? clock.tick(wallMs: wallMs)
        sequence += 1
        // Agent 1 is named after this node, as its record in the log is.
        let agentID = byUser ? nil
            : SyncLog.agentRecordID(agent?.rawValue ?? rowAgent.flatMap { $0.isEmpty ? nil : $0 } ?? AgentID.default.rawValue, node: node)
        try db.execute("""
            INSERT INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [Change.id(node: node, sequence: sequence), node, sequence, type, id, field, op.rawValue, entry,
                  try db.sealed(type, field, value), version.description, agentID, at])
        return version
    }
}