import Foundation
import IronPetKit

/// The database work behind `TaskStore.reopen`. It lives outside the store so the store's main-thread database calls stay as they were.
enum TaskReopen {
    /// What an item had when it was marked done, kept in memory for this run of the app so `reopen` can put it back.
    struct Snapshot {
        struct Note {
            var at: Double, by: String, text: String
            var node: String?, agent: String?, entry: String?
        }
        var item: TaskSuggestion
        /// The change-log entry id of each source, by position. Nil where the database has no entry column.
        var sourceEntries: [String?]
        var notes: [Note]
        var keys: [(scope: String, key: String)]
    }

    static func snapshot(_ item: TaskSuggestion, _ database: Database) throws -> Snapshot {
        try database.read { db in
            let hasEntry = try TaskStore.columns(db, "task_suggestion_sources").contains("entry")
            var entries: [String?] = Array(repeating: nil, count: item.sources.count)
            if hasEntry {
                for row in try db.rows("SELECT position, entry FROM task_suggestion_sources WHERE suggestion = ?", [item.id]) {
                    if let position = row[0] as? Int64, Int(position) < entries.count { entries[Int(position)] = row[1] as? String }
                }
            }
            let noteColumns = try TaskStore.columns(db, "task_suggestion_notes")
            func pick(_ name: String) -> String { noteColumns.contains(name) ? name : "NULL" }
            let node = NodeIdentity.nodeID(db)
            let notes = try db.rows("SELECT at, by, text, \(pick("node_id")), \(pick("agent_id")), \(pick("entry")), id FROM task_suggestion_notes WHERE item = ? ORDER BY id",
                                    [item.id]).compactMap { row -> Snapshot.Note? in
                guard let at = row[0] as? Double, let by = row[1] as? String, let text = row[2] as? String, let local = row[6] as? Int64 else { return nil }
                // A note with no entry id is logged as `<node>:note-<row id>`, so that is the id the other devices know it by.
                let entry = (row[5] as? String) ?? node.map { "\((row[3] as? String) ?? $0):note-\(local)" }
                return Snapshot.Note(at: at, by: by, text: text, node: row[3] as? String, agent: row[4] as? String, entry: entry)
            }
            let keys = try db.rows("SELECT automation, key FROM task_suggestion_keys WHERE item = ?", [item.id]).compactMap { row -> (String, String)? in
                guard let scope = row[0] as? String, let key = row[1] as? String else { return nil }
                return (scope, key)
            }
            return Snapshot(item: item, sourceEntries: entries, notes: notes, keys: keys)
        }
    }

    /// `InboxReopen.id(after: old)`, derived again from itself while that id is one this database closed.
    static func freeID(after old: String, _ database: Database) -> String {
        var id = InboxReopen.id(after: old)
        for _ in 0..<8 {
            let closed = (try? database.read { !(try $0.rows("SELECT 1 FROM task_suggestion_closed WHERE item = ? LIMIT 1", [id])).isEmpty }) ?? false
            guard closed else { break }
            id = InboxReopen.id(after: id)
        }
        return id
    }

    /// Drops the old id from Resolved today and the closed list.
    static func forget(_ oldID: String, _ database: Database) {
        try? database.write { db in
            try db.execute("DELETE FROM task_suggestion_resolved WHERE item = ?", [oldID])
            try db.execute("DELETE FROM task_suggestion_closed WHERE item = ?", [oldID])
        }
    }

    /// Writes the reopened item, its notes and its keys, drops the old id's resolved and closed rows, and logs the change, in one write.
    static func write(_ snapshot: Snapshot, as item: TaskSuggestion, from oldID: String, agent: AgentID?, now time: Date, provenanceColumns: Bool,
                      _ database: Database) throws {
        try database.write { db in
            let provenance = provenanceColumns ? Provenance.current(db, agent: agent ?? .default) : nil
            try TaskStore.insert(item, provenance, db)
            if try TaskStore.columns(db, "task_suggestion_sources").contains("entry") {
                for position in item.sources.indices {
                    let entry = snapshot.sourceEntries[position].map { InboxReopen.entry($0, on: item.id) } ?? "reopen:\(item.id)/\(position)"
                    try db.execute("UPDATE task_suggestion_sources SET entry = ? WHERE suggestion = ? AND position = ?", [entry, item.id, position])
                }
            }
            let noteColumns = try TaskStore.columns(db, "task_suggestion_notes")
            for note in snapshot.notes {
                try db.execute("INSERT INTO task_suggestion_notes(item, at, by, text) VALUES(?, ?, ?, ?)", [item.id, note.at, note.by, note.text])
                if noteColumns.contains("node_id") {
                    try db.execute("UPDATE task_suggestion_notes SET node_id = ?, agent_id = ? WHERE id = last_insert_rowid()",
                                   [note.node ?? provenance?.nodeID, note.agent ?? provenance?.agentID.rawValue])
                }
                if noteColumns.contains("entry"), let entry = note.entry {
                    try db.execute("UPDATE task_suggestion_notes SET entry = ? WHERE id = last_insert_rowid()", [InboxReopen.entry(entry, on: item.id)])
                }
            }
            for key in snapshot.keys {
                try db.execute("UPDATE task_suggestion_keys SET item = ? WHERE automation = ? AND key = ?", [item.id, key.scope, key.key])
            }
            try db.execute("DELETE FROM task_suggestion_resolved WHERE item = ?", [oldID])
            try db.execute("DELETE FROM task_suggestion_closed WHERE item = ?", [oldID])
            try SyncLog.record(db, agent: agent, now: time)
        }
    }
}

extension TaskSuggestion {
    /// The same item under another id.
    func reopened(as id: String) -> TaskSuggestion {
        TaskSuggestion(id: id, title: title, due: due, notes: notes, url: url, origin: origin, created: created, waitingOn: waitingOn, sourceRef: sourceRef,
                       sources: sources, labels: labels)
    }
}
