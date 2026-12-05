import Foundation

/// The public id of each record, kept in `ironpet.db` (`record_refs`). A ref names one record of one kind by that record's key: a
/// task's id, a job's id, an automation's id or a filter's id. A ref never changes and is never reused. The key stays the same, so
/// an old id (the key itself) keeps resolving to the same record, and stored references to it need no rewrite.
package struct RecordRefs {
    /// Version 551 is above every version in the app (the newest on main before this is 550). A database already at 550 must still get this table. Existing tasks and jobs get refs now;
    /// automations and filters get theirs the first time they are listed, since they are not in the database.
    package static let migrations: [Database.Migration] = [
        .init(551, "records: public refs for tasks and jobs", sql: """
            CREATE TABLE record_refs(ref TEXT PRIMARY KEY, kind TEXT NOT NULL, key TEXT NOT NULL, UNIQUE(kind, key)) WITHOUT ROWID;
            INSERT OR IGNORE INTO record_refs(ref, kind, key) SELECT 'task_' || lower(hex(randomblob(3))), 'task', id FROM task_items;
            INSERT OR IGNORE INTO record_refs(ref, kind, key) SELECT 'job_' || lower(hex(randomblob(3))), 'job', id FROM jobs;
            """),
    ]

    private let database: Database

    package init(database: Database) {
        self.database = database
    }

    /// The ref of one record, created when it has none yet. Nil when the database is unavailable.
    package func ref(_ kind: RecordKind, _ key: String) -> String? {
        refs(kind, [key])[key]
    }

    /// The refs of several records of one kind, created where missing. One write, so a list of tasks costs one round trip. Only the
    /// asked keys are read, so a long list of messages does not load every ref of its kind.
    package func refs(_ kind: RecordKind, _ keys: [String]) -> [String: String] {
        let wanted = Array(Set(keys))
        guard !wanted.isEmpty else { return [:] }
        do {
            return try database.write { db in
                var known: [String: String] = [:]
                for start in stride(from: 0, to: wanted.count, by: 500) {
                    let part = Array(wanted[start..<min(start + 500, wanted.count)])
                    let marks = part.map { _ in "?" }.joined(separator: ", ")
                    for row in try db.rows("SELECT key, ref FROM record_refs WHERE kind = ? AND key IN (\(marks))", [kind.rawValue] + part) {
                        if let key = row[0] as? String, let ref = row[1] as? String { known[key] = ref }
                    }
                }
                for key in wanted where known[key] == nil { known[key] = try Self.assign(db, kind, key) }
                return known
            }
        } catch {
            NSLog("ironpet: could not assign record ids: \(error.localizedDescription)")
            return [:]
        }
    }

    /// The ref of one record, created when it has none yet, inside a write that is already open, such as the change log's.
    package static func ref(_ db: Database.Connection, _ kind: RecordKind, _ key: String) throws -> String {
        if let known = try db.rows("SELECT ref FROM record_refs WHERE kind = ? AND key = ?", [kind.rawValue, key]).first?.first as? String {
            return known
        }
        return try assign(db, kind, key)
    }

    /// Makes a new ref for a key that has none and stores it.
    private static func assign(_ db: Database.Connection, _ kind: RecordKind, _ key: String) throws -> String {
        let ref = try RecordID.make(kind, taken: { ref in try !db.rows("SELECT 1 FROM record_refs WHERE ref = ?", [ref]).isEmpty })
        try db.execute("INSERT INTO record_refs(ref, kind, key) VALUES(?, ?, ?)", [ref, kind.rawValue, key])
        return ref
    }

    /// Records an existing ref for a key, such as one read from a meeting's marker file, so a database that lost its rows gets the
    /// same id back. When the key or the ref is already taken, the stored ref wins and is returned.
    package func adopt(_ ref: String, _ kind: RecordKind, _ key: String) -> String? {
        guard RecordID.parse(ref)?.kind == kind else { return self.ref(kind, key) }
        do {
            try database.write { db in
                try db.execute("INSERT OR IGNORE INTO record_refs(ref, kind, key) VALUES(?, ?, ?)", [ref, kind.rawValue, key])
            }
        } catch {
            NSLog("ironpet: could not record an id: \(error.localizedDescription)")
        }
        return self.ref(kind, key)
    }

    /// The record a ref names: its kind and key. Nil for a ref that does not exist.
    package func lookup(_ ref: String) -> (kind: RecordKind, key: String)? {
        guard let row = try? database.read({ try $0.rows("SELECT kind, key FROM record_refs WHERE ref = ?", [ref]) }).first,
              let kind = (row[0] as? String).flatMap(RecordKind.init(rawValue:)), let key = row[1] as? String else { return nil }
        return (kind, key)
    }

    /// Every record whose key is `key`, across kinds. An old id can match more than one kind, such as a task and a filter with the same slug.
    package func lookup(key: String) -> [(kind: RecordKind, ref: String)] {
        let rows = (try? database.read({ try $0.rows("SELECT kind, ref FROM record_refs WHERE key = ?", [key]) })) ?? []
        return rows.compactMap { row in
            guard let kind = (row[0] as? String).flatMap(RecordKind.init(rawValue:)), let ref = row[1] as? String else { return nil }
            return (kind, ref)
        }
    }
}
