import Foundation
import IronPetKit

/// The change log of the data that will sync between devices: the inbox, notifications, the agents list and memory. Every change is kept
/// field by field in `sync_changes`, with the node and agent that made it and a `FieldVersion` from this node's hybrid logical clock.
/// `sync_versions` holds the current version and value of every field, and a tombstone for a deleted record. Nothing here leaves the
/// device; peer sync will exchange the log.
///
/// The stores do not build changes themselves. Triggers on their tables mark each touched record in `sync_dirty`, and `record(_:agent:)`,
/// called by the store at the end of its `Database.write`, compares those records with `sync_versions` and logs only what differs. The
/// log is written in the store's transaction, so a rollback drops the data and the log together.
package enum SyncLog {
    /// Numbered above every migration in the app (review's 607 was the highest).
    package static let migrations: [Database.Migration] = [
        .init(608, "sync: a change log with field versions for the inbox, notifications, agents and memory") { db in
            try db.script(schema)
            try inboxColumns(db)
            try db.script(triggers)
            try backfill(db)
        },
    ]

    // MARK: Record types

    package static let inboxItem = "inbox_item"
    package static let notification = "notification"
    package static let agent = "agent"
    package static let memoryEntity = "memory_entity"
    package static let memoryClaim = "memory_claim"
    package static let memoryLink = "memory_link"

    /// The order touched records are logged in, so a page is logged before the claims appended to it.
    fileprivate static let order = [agent, inboxItem, notification, memoryEntity, memoryClaim, memoryLink]

    // MARK: Schema

    private static let schema = """
        CREATE TABLE sync_changes(id TEXT NOT NULL UNIQUE, node_id TEXT NOT NULL, sequence INTEGER NOT NULL, record_type TEXT NOT NULL,
                                  record_id TEXT NOT NULL, field TEXT NOT NULL, op TEXT NOT NULL, entry TEXT, value TEXT NOT NULL,
                                  version TEXT NOT NULL, agent_id TEXT NOT NULL, at REAL NOT NULL, UNIQUE(node_id, sequence));
        CREATE INDEX sync_changes_by_record ON sync_changes(record_type, record_id);
        CREATE TABLE sync_versions(record_type TEXT NOT NULL, record_id TEXT NOT NULL, field TEXT NOT NULL, version TEXT NOT NULL,
                                   value TEXT NOT NULL, PRIMARY KEY(record_type, record_id, field)) WITHOUT ROWID;
        CREATE TABLE sync_clock(id INTEGER PRIMARY KEY CHECK (id = 1), node_id TEXT NOT NULL, version TEXT, sequence INTEGER NOT NULL) WITHOUT ROWID;
        INSERT INTO sync_clock(id, node_id, version, sequence) SELECT 1, node_id, NULL, 0 FROM node_identity WHERE id = 1;
        CREATE TABLE sync_dirty(record_type TEXT NOT NULL, record_id TEXT NOT NULL, PRIMARY KEY(record_type, record_id)) WITHOUT ROWID;
        """

    /// Some databases reached a version above 591 without running it (the numbering problem of #450), so they have no notes table.
    /// It is created here with 591's own statements, and each column is added only when it is missing.
    private static func inboxColumns(_ db: Database.Connection) throws {
        try db.script("""
            CREATE TABLE IF NOT EXISTS task_suggestion_notes(id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT NOT NULL, at REAL NOT NULL,
                                                             by TEXT NOT NULL, text TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS task_suggestion_notes_by_item ON task_suggestion_notes(item, id);
            """)
        for (table, column, type) in [("task_suggestions", "node_id", "TEXT"), ("task_suggestions", "agent_id", "TEXT"),
                                      ("task_suggestions", "filed", "INTEGER"), ("task_suggestion_notes", "node_id", "TEXT"),
                                      ("task_suggestion_notes", "agent_id", "TEXT")]
            where try !TaskStore.columns(db, table).contains(column) {
            try db.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
        }
    }

    /// One `(table, record type, key)` per watched table. `key` names the record from the row alias `NEW` or `OLD`. A claim is keyed by
    /// its ref, which a deleted row still has in `OLD`. A link is keyed by its page, type and other page.
    private static let watched: [(table: String, type: String, key: (String) -> String)] = [
        ("task_suggestions", inboxItem, { "\($0).id" }),
        ("task_suggestion_sources", inboxItem, { "\($0).suggestion" }),
        ("task_suggestion_notes", inboxItem, { "\($0).item" }),
        ("notification_items", notification, { "\($0).id" }),
        ("notification_links", notification, { "\($0).notification" }),
        ("agents", agent, { "\($0).id" }),
        ("memory_entities", memoryEntity, { "\($0).id" }),
        ("memory_claims", memoryClaim, { "\($0).ref" }),
        ("memory_links", memoryLink, { "\($0).from_entity || '|' || \($0).type || '|' || \($0).to_entity" }),
    ]

    private static var triggers: String {
        watched.flatMap { table, type, key -> [String] in
            func mark(_ row: String) -> String { "INSERT OR IGNORE INTO sync_dirty(record_type, record_id) VALUES('\(type)', \(key(row)));" }
            return [
                "CREATE TRIGGER sync_\(table)_insert AFTER INSERT ON \(table) BEGIN \(mark("NEW")) END;",
                "CREATE TRIGGER sync_\(table)_update AFTER UPDATE ON \(table) BEGIN \(mark("OLD")) \(mark("NEW")) END;",
                "CREATE TRIGGER sync_\(table)_delete AFTER DELETE ON \(table) BEGIN \(mark("OLD")) END;",
            ]
        }.joined(separator: "\n")
    }

    // MARK: Recording

    /// Logs every record a trigger marked since the last call, then clears the marks. Call it inside the `Database.write` that changed
    /// the records, as its last step. `agent` is the agent that made the change. Does nothing when the database has no change log, as in
    /// a test that opens only one store's migrations.
    package static func record(_ db: Database.Connection, agent: AgentID = .default, now: Date = Date()) throws {
        guard var log = try Writer(db, now: now) else { return }
        try log.flush(agent: agent)
    }

    /// Drops the text memory's changes carried, for Forget Everything: the pages, claims and links stay in the log as changes and
    /// tombstones, with `null` for every value. Call it in the same `Database.write`, after `record` logged the deletes. Does nothing
    /// when the database has no change log.
    package static func forgetMemoryValues(_ db: Database.Connection) throws {
        guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
        let types = [memoryEntity, memoryClaim, memoryLink]
        try db.execute("UPDATE sync_changes SET value = 'null' WHERE record_type IN (?, ?, ?)", types)
        try db.execute("UPDATE sync_versions SET value = 'null' WHERE record_type IN (?, ?, ?, ?)", types + ["\(memoryEntity).claims"])
    }

    /// Logs one baseline `set` per field of every record already there, and one `append` per entry, stamped with this node.
    private static func backfill(_ db: Database.Connection) throws {
        let marks = """
            INSERT OR IGNORE INTO sync_dirty SELECT 'agent', id FROM agents;
            INSERT OR IGNORE INTO sync_dirty SELECT 'inbox_item', id FROM task_suggestions;
            INSERT OR IGNORE INTO sync_dirty SELECT 'notification', id FROM notification_items;
            INSERT OR IGNORE INTO sync_dirty SELECT 'memory_entity', id FROM memory_entities;
            INSERT OR IGNORE INTO sync_dirty SELECT 'memory_claim', ref FROM memory_claims WHERE ref IS NOT NULL AND invalid_at IS NULL;
            INSERT OR IGNORE INTO sync_dirty SELECT 'memory_link', from_entity || '|' || type || '|' || to_entity FROM memory_links;
            """
        try db.script(marks)
        guard var log = try Writer(db, now: Date()) else { return }
        try log.flush(agent: nil)
    }

    // MARK: Reading

    /// The changes in log order. For tests and for the peer sync that will read them.
    package static func changes(_ db: Database.Connection, after sequence: Int64 = 0) throws -> [Change] {
        try db.rows("""
            SELECT id, record_type, record_id, field, op, entry, value, version, node_id, agent_id FROM sync_changes
            WHERE sequence > ? ORDER BY sequence
            """, [sequence]).compactMap { row in
            guard let id = row[0] as? String, let type = row[1] as? String, let record = row[2] as? String, let field = row[3] as? String,
                  let op = (row[4] as? String).flatMap(Change.Op.init(rawValue:)), let value = row[6] as? String,
                  let version = (row[7] as? String).flatMap(FieldVersion.init), let node = row[8] as? String, let agent = row[9] as? String
            else { return nil }
            return Change(id: id, recordType: type, recordID: record, field: field, op: op, entry: row[5] as? String, value: value,
                          version: version, nodeID: node, agentID: agent)
        }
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

    /// A column value as JSON text: a string, a number or `null`.
    package static func json(_ value: Database.Value) -> String {
        switch value {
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

/// One run of `SyncLog.record`: the clock and the sequence, read at the start and saved at the end, inside the caller's transaction.
private struct Writer {
    let db: Database.Connection
    let node: String
    var clock: HybridClock
    var sequence: Int64
    let wallMs: Int64
    let at: Double
    /// The agent of this run. Nil during the backfill, where each row names its own agent or falls back to `agent_default`.
    var agent: AgentID?

    init?(_ db: Database.Connection, now: Date) throws {
        guard let row = (try? db.rows("SELECT node_id, version, sequence FROM sync_clock WHERE id = 1"))?.first,
              let node = row[0] as? String else { return nil }
        self.db = db
        self.node = node
        clock = HybridClock(node: node, last: (row[1] as? String).flatMap(FieldVersion.init))
        sequence = row[2] as? Int64 ?? 0
        wallMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        at = now.timeIntervalSince1970
    }

    mutating func flush(agent: AgentID?) throws {
        self.agent = agent
        let marked = try db.rows("SELECT record_type, record_id FROM sync_dirty").compactMap { row -> (String, String)? in
            guard let type = row[0] as? String, let id = row[1] as? String else { return nil }
            return (type, id)
        }
        guard !marked.isEmpty else { return }
        let rank = Dictionary(uniqueKeysWithValues: SyncLog.order.enumerated().map { ($1, $0) })
        for (type, id) in marked.sorted(by: { (rank[$0.0] ?? 99, $0.1) < (rank[$1.0] ?? 99, $1.1) }) {
            switch type {
            case SyncLog.inboxItem: try inboxItem(id)
            case SyncLog.notification: try notification(id)
            case SyncLog.agent: try agentRecord(id)
            case SyncLog.memoryEntity: try memoryEntity(id)
            case SyncLog.memoryClaim: try memoryClaim(id)
            case SyncLog.memoryLink: try memoryLink(id)
            default: break
            }
        }
        try db.execute("DELETE FROM sync_dirty")
        try db.execute("UPDATE sync_clock SET version = ?, sequence = ? WHERE id = 1", [clock.last?.description, sequence])
    }

    // MARK: Records

    private mutating func inboxItem(_ id: String) throws {
        let columns = ["title", "due", "notes", "url", "meeting", "automation", "automation_name", "created", "waiting_on", "source_ref"]
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")), agent_id FROM task_suggestions WHERE id = ?", [id]).first else {
            return try delete(SyncLog.inboxItem, id)
        }
        let rowAgent = row[columns.count] as? String
        try set(SyncLog.inboxItem, id, Array(zip(columns, row.prefix(columns.count))), rowAgent: rowAgent)
        for source in try db.rows("SELECT position, kind, ref, url, label FROM task_suggestion_sources WHERE suggestion = ? ORDER BY position", [id]) {
            guard let position = source[0] as? Int64 else { continue }
            let value = SyncLog.json(["kind": source[1], "ref": source[2], "url": source[3], "label": source[4]])
            try append(SyncLog.inboxItem, id, field: "sources", entry: "\(node):\(id)/\(position)", value: value, replaceable: true, rowAgent: rowAgent)
        }
        for note in try db.rows("SELECT id, at, by, text, node_id, agent_id FROM task_suggestion_notes WHERE item = ? ORDER BY id", [id]) {
            guard let local = note[0] as? Int64 else { continue }
            let value = SyncLog.json(["at": note[1], "by": note[2], "text": note[3]])
            try append(SyncLog.inboxItem, id, field: "added_notes", entry: "\(note[4] as? String ?? node):note-\(local)", value: value,
                       replaceable: false, rowAgent: note[5] as? String)
        }
    }

    private mutating func notification(_ id: String) throws {
        let columns = ["created", "source", "type", "title", "summary", "description", "read"]
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")), agent_id FROM notification_items WHERE id = ?", [id]).first else {
            return try delete(SyncLog.notification, id)
        }
        let rowAgent = row[columns.count] as? String
        try set(SyncLog.notification, id, Array(zip(columns, row.prefix(columns.count))), rowAgent: rowAgent)
        for link in try db.rows("SELECT position, kind, ref, label FROM notification_links WHERE notification = ? ORDER BY position", [id]) {
            guard let position = link[0] as? Int64 else { continue }
            let value = SyncLog.json(["kind": link[1], "ref": link[2], "label": link[3]])
            try append(SyncLog.notification, id, field: "links", entry: "\(id)/\(position)", value: value, replaceable: true, rowAgent: rowAgent)
        }
    }

    /// `legacy_imported` is this install's own bookkeeping and is not logged.
    private mutating func agentRecord(_ id: String) throws {
        let columns = ["number", "name", "pet", "agent_cli", "model", "cli_models", "instructions", "permissions", "enabled", "device_id",
                       "voice_model", "created", "updated"]
        let record = SyncLog.agentRecordID(id, node: node)
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")) FROM agents WHERE id = ?", [id]).first else {
            return try delete(SyncLog.agent, record)
        }
        try set(SyncLog.agent, record, Array(zip(columns, row)), rowAgent: nil)
    }

    private mutating func memoryEntity(_ id: String) throws {
        let columns = ["type", "name", "aliases", "identifiers", "mentions", "ref", "sources"]
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")) FROM memory_entities WHERE id = ?", [id]).first else {
            return try delete(SyncLog.memoryEntity, id)
        }
        try set(SyncLog.memoryEntity, id, Array(zip(columns, row)), rowAgent: nil)
    }

    /// A claim is appended to its page once, under its ref. Later changes to its page, date, sources or pin are `set`s on the claim
    /// itself, and invalidating it (forget, an edit that replaces it) deletes it. An undo that makes it valid again sets every field.
    private mutating func memoryClaim(_ ref: String) throws {
        let columns = ["entity", "date", "sources", "pinned"]
        let row = try db.rows("SELECT entity, date, sources, pinned, text, invalid_at, agent_id FROM memory_claims WHERE ref = ?", [ref]).first
        let valid = row.map { $0[5] == nil || $0[5] is NSNull } ?? false
        let known = try !db.rows("SELECT 1 FROM sync_versions WHERE record_type = ? AND record_id = ? LIMIT 1", [SyncLog.memoryClaim, ref]).isEmpty
        guard let row, valid else {
            if known { try delete(SyncLog.memoryClaim, ref) }
            return
        }
        let fields = Array(zip(columns, row.prefix(columns.count)))
        let rowAgent = row[6] as? String
        guard known else {
            guard let entity = row[0] as? String else { return }
            var object = Dictionary(uniqueKeysWithValues: fields.map { ($0.0, $0.1) })
            object["text"] = row[4]
            let version = try log(.append, SyncLog.memoryEntity, entity, field: "claims", entry: ref, value: SyncLog.json(object), rowAgent: rowAgent)
            // The claim's fields take their value from this append, so a later change to one of them is a `set` with a higher version.
            for (field, value) in fields { try store(SyncLog.memoryClaim, ref, field, version, SyncLog.json(value)) }
            return
        }
        try set(SyncLog.memoryClaim, ref, fields, rowAgent: rowAgent)
    }

    private mutating func memoryLink(_ key: String) throws {
        let parts = key.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return }
        let columns = ["first_seen", "last_seen", "count", "sources"]
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")) FROM memory_links WHERE from_entity = ? AND type = ? AND to_entity = ?",
                                    [parts[0], parts[1], parts[2]]).first else {
            return try delete(SyncLog.memoryLink, key)
        }
        try set(SyncLog.memoryLink, key, Array(zip(columns, row)), rowAgent: nil)
    }

    // MARK: Operations

    /// Logs a `set` for each field whose value differs from the stored one. A record that is deleted, or that was never logged, gets
    /// every field.
    private mutating func set(_ type: String, _ id: String, _ fields: [(String, Database.Value)], rowAgent: String?) throws {
        let stored = Dictionary(try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id])
            .compactMap { row -> (String, (value: String, version: String))? in
                guard let field = row[0] as? String, let value = row[1] as? String, let version = row[2] as? String else { return nil }
                return (field, (value, version))
            }, uniquingKeysWith: { a, _ in a })
        // Deleted while the tombstone is newer than every field.
        let deleted = stored[""].map { tombstone in stored.allSatisfy { $0.key.isEmpty || $0.value.version < tombstone.version } } ?? false
        for (field, value) in fields {
            let text = SyncLog.json(value)
            guard deleted || stored[field]?.value != text else { continue }
            let version = try log(.set, type, id, field: field, entry: nil, value: text, rowAgent: rowAgent)
            try store(type, id, field, version, text)
        }
    }

    /// Logs an entry of a list field once. A `replaceable` entry (a source whose page changed) is logged again under the same entry id
    /// when its value changes. The field versions of the record do not change.
    private mutating func append(_ type: String, _ id: String, field: String, entry: String, value: String, replaceable: Bool, rowAgent: String?) throws {
        let entryType = "\(type).\(field)"
        let stored = try db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'entry'", [entryType, entry]).first?.first as? String
        guard stored == nil || (replaceable && stored != value) else { return }
        let version = try log(.append, type, id, field: field, entry: entry, value: value, rowAgent: rowAgent)
        try store(entryType, entry, "entry", version, value)
    }

    /// Logs a delete and keeps a tombstone above every field version of the record. Nothing happens for a record that was never logged
    /// or that is already deleted.
    private mutating func delete(_ type: String, _ id: String) throws {
        let versions = try db.rows("SELECT field, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id])
            .compactMap { row -> (String, FieldVersion)? in
                guard let field = row[0] as? String, let version = (row[1] as? String).flatMap(FieldVersion.init) else { return nil }
                return (field, version)
            }
        guard !versions.isEmpty else { return }
        let fieldMax = versions.filter { !$0.0.isEmpty }.map(\.1).max()
        if let tombstone = versions.first(where: { $0.0.isEmpty })?.1, fieldMax.map({ $0 < tombstone }) ?? true { return }
        let version = try log(.delete, type, id, field: "", entry: nil, value: "null", rowAgent: nil, after: fieldMax)
        try store(type, id, "", version, "null")
    }

    private func store(_ type: String, _ id: String, _ field: String, _ version: FieldVersion, _ value: String) throws {
        try db.execute("""
            INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(record_type, record_id, field) DO UPDATE SET version = excluded.version, value = excluded.value
            """, [type, id, field, version.description, value])
    }

    @discardableResult
    private mutating func log(_ op: Change.Op, _ type: String, _ id: String, field: String, entry: String?, value: String, rowAgent: String?,
                              after seen: FieldVersion? = nil) throws -> FieldVersion {
        let version = seen.map { clock.receive($0, wallMs: wallMs) } ?? clock.tick(wallMs: wallMs)
        sequence += 1
        // Agent 1 is named after this node, as its record in the log is.
        let agentID = SyncLog.agentRecordID(agent?.rawValue ?? rowAgent.flatMap { $0.isEmpty ? nil : $0 } ?? AgentID.default.rawValue, node: node)
        try db.execute("""
            INSERT INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [Change.id(node: node, sequence: sequence), node, sequence, type, id, field, op.rawValue, entry, value, version.description,
                  agentID, at])
        return version
    }
}
