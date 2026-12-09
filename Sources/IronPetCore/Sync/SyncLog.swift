import Foundation
import IronPetKit

/// The change log of the data that will sync between devices: the inbox, notifications, the agents list, memory, chats, meetings, screen
/// text, automations with their runs, and dashboards. Every change is kept field by field in `sync_changes`, with the node and agent that made it and a
/// `FieldVersion` from this node's hybrid logical clock.
/// `sync_versions` holds the current version and value of every field, and a tombstone for a deleted record. Nothing here leaves the
/// device; peer sync will exchange the log.
///
/// The stores do not build changes themselves. Triggers on their tables mark each touched record in `sync_dirty`, and `record(_:agent:)`,
/// called by the store at the end of its `Database.write`, compares those records with `sync_versions` and logs only what differs. The
/// log is written in the store's transaction, so a rollback drops the data and the log together. Chats and meetings are files, not rows:
/// `SyncFiles` logs them with `log(_:_:agent:)`, and catches up on the files the log missed.
extension SyncLog {
    /// Numbered above every migration in the app (the journal's 608 was the highest).
    package static let migrations: [Database.Migration] = [
        .init(609, "sync: a change log with field versions for the inbox, notifications, agents and memory") { db in
            try db.script(schema609)
            try inboxColumns(db)
            try db.script(triggers)
            try backfill(db)
        },
        .init(610, "sync: log chats, meetings, screen text and automation runs") { db in
            try db.script(SyncFiles.schema)
            try appendTriggers(db)
            try backfillAppends(db)
        },
        .init(611, "sync: log automations.json and dashboards, with a null agent for the user's hand edits") { db in
            try db.script(nullableAgent)
        },
        .init(613, "sync: inbox sources and notes keep the entry id they were logged under") { db in
            try entryColumns(db)
        },
        // Before the merge engine, a push from the phone was only kept in `sync_changes` (the exchange's stand-in). Those rows count in
        // this Mac's vector, so the phone never sends them again: they are merged here once.
        .init(614, "sync: merge the changes a push kept before the merge engine") { db in
            try replayKept(db)
        },
        // Automations and dashboards are files, written after the merge's transaction. 614 may have merged some before this table
        // existed, so every record another node logged starts out waiting.
        .init(615, "sync: automations and dashboards that wait for their files to take merged changes") { db in
            try db.script(SyncFiles.pendingSchema)
            try SyncFiles.markOthers(db)
        },
        // After memory's 630: a fact the user unpinned marks its page, which logs it as an `unpinned` entry.
        .init(631, "sync: log the facts the user unpinned") { db in
            guard try !TaskStore.columns(db, "memory_unpinned").isEmpty else { return }
            try db.script("""
                CREATE TRIGGER sync_memory_unpinned_insert AFTER INSERT ON memory_unpinned
                BEGIN INSERT OR IGNORE INTO sync_dirty(record_type, record_id) VALUES('\(memoryEntity)', NEW.entity); END;
                CREATE TRIGGER sync_memory_unpinned_update AFTER UPDATE ON memory_unpinned
                BEGIN INSERT OR IGNORE INTO sync_dirty(record_type, record_id) VALUES('\(memoryEntity)', NEW.entity); END;
                INSERT OR IGNORE INTO sync_dirty SELECT DISTINCT '\(memoryEntity)', entity FROM memory_unpinned;
                """)
            guard var log = try SyncLogWriter(db, now: Date()) else { return }
            try log.flush(agent: nil)
        },
        // A Mac that customised its pet before the record existed logs it once, so a pairing has a value to compare. The bundled
        // defaults log nothing: a pet the user chose wins over an untouched one. The agent's last edit time stands in for the time of
        // the change, so the Mac whose pet changed last wins, not the Mac that updated last.
        .init(642, "sync: log the pet as one record") { db in
            guard let row = try db.rows("SELECT name, pet, updated FROM agents WHERE id = ?", [AgentID.default.rawValue]).first,
                  let name = row[0] as? String, name != "Ghost" || row[1] != nil else { return }
            let edited = (row[2] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            try logPet(db, name: name, sprite: row[1] as? String, now: min(edited, Date()))
        },
    ]

    /// Logs the pet's name and sprite as the user's change. Only a field whose value differs from the logged one becomes a change.
    package static func logPet(_ db: Database.Connection, name: String, sprite: String?, now: Date = Date()) throws {
        try log(db, Snapshot(type: pet, id: pet, fields: [("name", name), ("sprite", sprite)]), agent: nil, now: now)
    }

    /// The entry id of an unpinned fact: unique across pages, since entry ids are.
    static func unpinnedEntry(_ page: String, _ key: String) -> String { page + "|" + key }

    // MARK: Marks

    /// Marks in `sync_dirty` for rows that are appended to another record: a capture, an automation run, an automation log line.
    fileprivate static let screenCapture = "screen_capture"
    fileprivate static let automationRun = "automation_run"
    fileprivate static let automationLog = "automation_log"

    /// The order touched records are logged in, so a page is logged before the claims appended to it.
    fileprivate static let order = [agent, inboxItem, notification, memoryEntity, memoryClaim, memoryLink, screenCapture, automationRun, automationLog]

    // MARK: Schema

    /// Migration 609's tables, kept as they ran. `SyncLog.schema` is the shape they reached after 611.
    private static let schema609 = """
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

    /// `agent_id` takes `NULL` for a change the user made by editing a file by hand. SQLite cannot drop `NOT NULL` from a column, so the
    /// table is copied.
    private static let nullableAgent = """
        CREATE TABLE sync_changes_611(id TEXT NOT NULL UNIQUE, node_id TEXT NOT NULL, sequence INTEGER NOT NULL, record_type TEXT NOT NULL,
                                      record_id TEXT NOT NULL, field TEXT NOT NULL, op TEXT NOT NULL, entry TEXT, value TEXT NOT NULL,
                                      version TEXT NOT NULL, agent_id TEXT, at REAL NOT NULL, UNIQUE(node_id, sequence));
        INSERT INTO sync_changes_611 SELECT id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at
            FROM sync_changes;
        DROP TABLE sync_changes;
        ALTER TABLE sync_changes_611 RENAME TO sync_changes;
        CREATE INDEX sync_changes_by_record ON sync_changes(record_type, record_id);
        """

    /// Merges every other node's row in the log once (migration 614). It runs today's merge and table code, which later migrations may
    /// change, so it runs in a savepoint: a failure rolls the replay back and is logged, and the database still opens. Only a database
    /// that received a push before the merge engine has such rows, so the others read one row.
    static func replayKept(_ db: Database.Connection) throws {
        guard let own = NodeIdentity.nodeID(db),
              try !db.rows("SELECT 1 FROM sync_changes WHERE node_id <> ? LIMIT 1", [own]).isEmpty else { return }
        try db.execute("SAVEPOINT sync_replay")
        do {
            try apply(db, try changes(db).filter { $0.nodeID != own }, replay: true)
            try db.execute("RELEASE sync_replay")
        } catch {
            try db.execute("ROLLBACK TO sync_replay")
            try db.execute("RELEASE sync_replay")
            NSLog("ironpet: could not merge the changes kept before the merge engine: \(error.localizedDescription)")
        }
    }

    /// A source or note that came from another node keeps the entry id it has there, so logging the item again does not append it a
    /// second time under a local id. The rows already there get the id the log gave them.
    private static func entryColumns(_ db: Database.Connection) throws {
        for table in ["task_suggestion_sources", "task_suggestion_notes"] where try !TaskStore.columns(db, table).contains("entry") {
            try db.execute("ALTER TABLE \(table) ADD COLUMN entry TEXT")
        }
        guard let node = NodeIdentity.nodeID(db) else { return }
        try db.execute("UPDATE task_suggestion_sources SET entry = ? || ':' || suggestion || '/' || position WHERE entry IS NULL", [node])
        try db.execute("UPDATE task_suggestion_notes SET entry = COALESCE(node_id, ?) || ':note-' || id WHERE entry IS NULL", [node])
    }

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

    /// Captures, automation runs and their log lines are only ever added, so only an insert marks them. A prune deletes them from
    /// their tables and leaves the log alone; `forgetScreenText` blanks the text of captures that are gone.
    /// A database that reached a high version without a store's early migrations (#450) can lack one of these tables, so each one
    /// that is missing is skipped.
    private static let appended = [("capture", screenCapture), ("automation_runs", automationRun), ("automation_logs", automationLog)]

    private static func appendTriggers(_ db: Database.Connection) throws {
        for (table, type) in appended where try !TaskStore.columns(db, table).isEmpty {
            try db.execute("""
                CREATE TRIGGER sync_\(table)_insert AFTER INSERT ON \(table)
                BEGIN INSERT OR IGNORE INTO sync_dirty(record_type, record_id) VALUES('\(type)', CAST(NEW.id AS TEXT)); END
                """)
        }
    }

    // MARK: Recording

    /// Logs every record a trigger marked since the last call, then clears the marks. Call it inside the `Database.write` that changed
    /// the records, as its last step. `agent` is the agent that made the change, nil for the user in the app: the changes then carry a
    /// null agent id. Does nothing when the database has no change log, as in a test that opens only one store's migrations.
    package static func record(_ db: Database.Connection, agent: AgentID? = .default, now: Date = Date()) throws {
        guard var log = try SyncLogWriter(db, now: now) else { return }
        log.byUser = agent == nil
        try log.flush(agent: agent)
    }

    /// Drops the text memory's changes carried, for Forget Everything: the pages, claims and links stay in the log as changes and
    /// tombstones, with `null` for every value. Call it in the same `Database.write`, after `record` logged the deletes. Does nothing
    /// when the database has no change log.
    package static func forgetMemoryValues(_ db: Database.Connection) throws {
        guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
        // `memoryPage` rows are the phone's, merged into the log here by a push.
        let types = [memoryEntity, memoryClaim, memoryLink, memoryPage]
        try db.execute("UPDATE sync_changes SET value = 'null' WHERE record_type IN (?, ?, ?, ?)", types)
        try db.execute("UPDATE sync_versions SET value = 'null' WHERE record_type IN (?, ?, ?, ?, ?, ?)",
                       types + ["\(memoryEntity).claims", "\(memoryEntity).unpinned"])
    }

    /// Blanks the logged text of captures that are no longer stored, for a prune and Delete all captures: their entries stay in the
    /// log with `null` as the value. Call it in the same `Database.write`, after the delete. Does nothing when the database has no
    /// change log.
    package static func forgetScreenText(_ db: Database.Connection) throws {
        guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
        let gone = """
            SELECT ref FROM record_refs WHERE kind = 'screen' AND CAST(key AS INTEGER) NOT IN (SELECT id FROM capture)
            """
        try db.execute("UPDATE sync_changes SET value = 'null' WHERE record_type = ? AND value <> 'null' AND entry IN (\(gone))", [screen])
        try db.execute("UPDATE sync_versions SET value = 'null' WHERE record_type = ? AND value <> 'null' AND record_id IN (\(gone))",
                       ["\(screen).captures"])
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
        guard var log = try SyncLogWriter(db, now: Date()) else { return }
        try log.flush(agent: nil)
    }

    /// Logs one baseline `append` for every capture with text, automation run and automation log line already stored, stamped with
    /// this node. A capture gets its `screen_` ref and a run its `run_` ref here when it had none.
    private static func backfillAppends(_ db: Database.Connection) throws {
        for (table, type) in appended where try !TaskStore.columns(db, table).isEmpty {
            try db.execute("INSERT OR IGNORE INTO sync_dirty SELECT '\(type)', CAST(id AS TEXT) FROM \(table)")
        }
        guard var log = try SyncLogWriter(db, now: Date()) else { return }
        try log.flush(agent: nil)
    }
}

// MARK: Readers

/// The Mac's readers: one per table the triggers watch, run by `SyncLog.record`.
extension SyncLogWriter {
    mutating func flush(agent: AgentID?) throws {
        self.agent = agent
        let marked = try db.rows("SELECT record_type, record_id FROM sync_dirty").compactMap { row -> (String, String)? in
            guard let type = row[0] as? String, let id = row[1] as? String else { return nil }
            return (type, id)
        }
        guard !marked.isEmpty else { return }
        let rank = Dictionary(uniqueKeysWithValues: SyncLog.order.enumerated().map { ($1, $0) })
        // Row ids sort as numbers, so captures, runs and log lines are appended in the order they were stored.
        func key(_ mark: (String, String)) -> (Int, Int64, String) { (rank[mark.0] ?? 99, Int64(mark.1) ?? 0, mark.1) }
        for (type, id) in marked.sorted(by: { key($0) < key($1) }) {
            switch type {
            case SyncLog.inboxItem: try inboxItem(id)
            case SyncLog.notification: try notification(id)
            case SyncLog.agent: try agentRecord(id)
            case SyncLog.memoryEntity: try memoryEntity(id)
            case SyncLog.memoryClaim: try memoryClaim(id)
            case SyncLog.memoryLink: try memoryLink(id)
            case SyncLog.screenCapture: try screenCapture(id)
            case SyncLog.automationRun: try automationRun(id)
            case SyncLog.automationLog: try automationLog(id)
            default: break
            }
        }
        try db.execute("DELETE FROM sync_dirty")
        try save()
    }

    // MARK: Records

    private mutating func inboxItem(_ id: String) throws {
        let columns = ["title", "due", "notes", "url", "meeting", "automation", "automation_name", "created", "waiting_on", "source_ref"]
        // The labels column exists from migration 635, after this log's 609. It is NULL until a label is first set, and then the field is
        // logged as a JSON array, so an item that never had one logs nothing.
        let hasLabels = try TaskStore.columns(db, "task_suggestions").contains("labels")
        guard let row = try db.rows("SELECT \(columns.joined(separator: ", ")), agent_id\(hasLabels ? ", labels" : "") FROM task_suggestions WHERE id = ?", [id]).first else {
            return try delete(SyncLog.inboxItem, id)
        }
        let rowAgent = row[columns.count] as? String
        var fields = Array(zip(columns, row.prefix(columns.count)))
        if hasLabels, let labels = row[columns.count + 1] as? String { fields.append(("labels", SyncLog.JSONText(InboxLabels.encode(InboxLabels.parse(labels))))) }
        try set(SyncLog.inboxItem, id, fields, rowAgent: rowAgent)
        // A source or note from another node has the entry id it was logged under there. Before migration 613 there is no such column.
        let entries = try TaskStore.columns(db, "task_suggestion_sources").contains("entry")
        for source in try db.rows("SELECT position, kind, ref, url, label\(entries ? ", entry" : "") FROM task_suggestion_sources WHERE suggestion = ? ORDER BY position", [id]) {
            guard let position = source[0] as? Int64 else { continue }
            let value = SyncLog.json(["kind": source[1], "ref": source[2], "url": source[3], "label": source[4]])
            let entry = (entries ? source[5] as? String : nil) ?? "\(node):\(id)/\(position)"
            try append(SyncLog.inboxItem, id, field: "sources", entry: entry, value: value, replaceable: true, rowAgent: rowAgent)
        }
        for note in try db.rows("SELECT id, at, by, text, node_id, agent_id\(entries ? ", entry" : "") FROM task_suggestion_notes WHERE item = ? ORDER BY id", [id]) {
            guard let local = note[0] as? Int64 else { continue }
            let value = SyncLog.json(["at": note[1], "by": note[2], "text": note[3]])
            let entry = (entries ? note[6] as? String : nil) ?? "\(note[4] as? String ?? node):note-\(local)"
            try append(SyncLog.inboxItem, id, field: "added_notes", entry: entry, value: value, replaceable: false, rowAgent: note[5] as? String)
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
        // An alias or identifier the list had in the log and the row no longer has was removed here. The removal is an entry of its own,
        // so it holds against a device that still lists the item.
        for (column, value) in zip(columns, row) where column == "aliases" || column == "identifiers" {
            guard let before = try SyncLog.members(db, SyncLog.memoryEntity, id, column) else { continue }
            let kept = Set(((value as? String) ?? "").split(separator: "\n").map { SyncLog.memberKey(String($0)) })
            for item in before where !kept.contains(SyncLog.memberKey(item)) {
                let key = SyncLog.memberKey(item)
                try append(SyncLog.memoryEntity, id, field: SyncLog.removalField(column), entry: SyncLog.removalEntry(id, column, key),
                           value: SyncLog.json(["text": item, "at": Date().timeIntervalSince1970]), replaceable: true, rowAgent: nil)
            }
        }
        try set(SyncLog.memoryEntity, id, Array(zip(columns, row)), rowAgent: nil)
        // A fact the user unpinned, or edited while pinned, so no node's scan pins it again. Replaceable, because Forget Everything leaves
        // the entry's version behind: unpinning the fact again later must log it again, newer than the page's delete. Migration 609's
        // backfill runs before memory's 630 made the table.
        guard try !TaskStore.columns(db, "memory_unpinned").isEmpty else { return }
        for unpinned in try db.rows("SELECT key, text, at FROM memory_unpinned WHERE entity = ? ORDER BY at, key", [id]) {
            guard let key = unpinned[0] as? String else { continue }
            try append(SyncLog.memoryEntity, id, field: "unpinned", entry: SyncLog.unpinnedEntry(id, key),
                       value: SyncLog.json(["text": unpinned[1], "at": unpinned[2]]), replaceable: true, rowAgent: nil)
        }
    }

    /// A claim is appended to its page once, under its ref. Later changes to its page, date, sources or pin are `set`s on the claim
    /// itself, and invalidating it (forget, an edit that replaces it) deletes it. An undo that makes it valid again sets every field.
    private mutating func memoryClaim(_ ref: String) throws {
        let columns = ["entity", "date", "sources", "pinned", "work"]
        // Migration 609's backfill runs before memory's 630 added `work`, whose default is 0.
        let work = try TaskStore.columns(db, "memory_claims").contains("work") ? "work" : "0"
        let row = try db.rows("SELECT entity, date, sources, pinned, \(work), text, invalid_at, agent_id FROM memory_claims WHERE ref = ?", [ref]).first
        let valid = row.map { $0[6] == nil || $0[6] is NSNull } ?? false
        let known = try !db.rows("SELECT 1 FROM sync_versions WHERE record_type = ? AND record_id = ? LIMIT 1", [SyncLog.memoryClaim, ref]).isEmpty
        guard let row, valid else {
            if known { try delete(SyncLog.memoryClaim, ref) }
            return
        }
        let fields = Array(zip(columns, row.prefix(columns.count)))
        let rowAgent = row[7] as? String
        guard known else {
            guard let entity = row[0] as? String else { return }
            var object = Dictionary(uniqueKeysWithValues: fields.map { ($0.0, $0.1) })
            object["text"] = row[5]
            let version = try log(.append, SyncLog.memoryEntity, entity, field: "claims", entry: ref, value: SyncLog.json(object), rowAgent: rowAgent)
            // The claim's fields take their value from this append, so a later change to one of them is a `set` with a higher version.
            for (field, value) in fields { try store(SyncLog.memoryClaim, ref, field, version, SyncLog.json(value)) }
            return
        }
        try set(SyncLog.memoryClaim, ref, fields, rowAgent: rowAgent)
    }

    /// The key is matched the way the triggers build it, since a page name may hold a `|` and the key cannot be split back.
    private mutating func memoryLink(_ key: String) throws {
        let columns = ["first_seen", "last_seen", "count", "sources"]
        guard let row = try db.rows("""
            SELECT \(columns.joined(separator: ", ")) FROM memory_links WHERE from_entity || '|' || type || '|' || to_entity = ?
            """, [key]).first else {
            return try delete(SyncLog.memoryLink, key)
        }
        try set(SyncLog.memoryLink, key, Array(zip(columns, row)), rowAgent: nil)
    }

    /// A capture's text, appended to this node's screen record under the capture's `screen_` ref. The screenshot and the tree are not
    /// logged, and a capture with no text logs nothing.
    private mutating func screenCapture(_ id: String) throws {
        guard let rowID = Int64(id),
              let row = try db.rows("SELECT at, app, app_name, title, url, trigger, text FROM capture WHERE id = ?", [rowID]).first,
              let text = row[6] as? String, !text.isEmpty else { return }
        let ref = try RecordRefs.ref(db, .screen, id)
        let value = SyncLog.json(["at": row[0], "app": row[1], "app_name": row[2], "title": row[3], "url": row[4], "trigger": row[5], "text": text])
        try append(SyncLog.screen, node, field: "captures", entry: ref, value: value, replaceable: false, rowAgent: nil)
    }

    /// An automation run, appended to its automation under the run's `run_` ref, with the agent stored on the run.
    private mutating func automationRun(_ id: String) throws {
        guard let rowID = Int64(id),
              let row = try db.rows("SELECT automation, at, outcome, output, agent_id FROM automation_runs WHERE id = ?", [rowID]).first,
              let automation = row[0] as? String else { return }
        let ref = try RecordRefs.ref(db, .run, id)
        let value = SyncLog.json(["at": row[1], "outcome": row[2], "output": row[3]])
        try append(SyncLog.automation, automation, field: "runs", entry: ref, value: value, replaceable: false, rowAgent: row[4] as? String)
    }

    /// A line of an automation's execution log. The line has no agent column: the change carries the agent of the write, and in the
    /// backfill the agent of the automation's newest run.
    private mutating func automationLog(_ id: String) throws {
        guard let rowID = Int64(id),
              let row = try db.rows("SELECT automation, at, duration, outcome, summary, detail FROM automation_logs WHERE id = ?", [rowID]).first,
              let automation = row[0] as? String else { return }
        let rowAgent = agent == nil
            ? try db.rows("SELECT agent_id FROM automation_runs WHERE automation = ? AND agent_id IS NOT NULL ORDER BY id DESC LIMIT 1",
                          [automation]).first?.first as? String
            : nil
        let value = SyncLog.json(["at": row[1], "duration": row[2], "outcome": row[3], "summary": row[4], "detail": row[5]])
        try append(SyncLog.automation, automation, field: "logs", entry: "\(node):log-\(id)", value: value, replaceable: false, rowAgent: rowAgent)
    }
}
