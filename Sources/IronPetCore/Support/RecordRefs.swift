import Foundation

/// The public id of each record, kept in `ironpet.db` (`record_refs`). A ref names one record of one kind by that record's key: a
/// task's id, a job's id, an automation's id or a filter's id. A ref never changes and is never reused. The key stays the same, so
/// an old id (the key itself) keeps resolving to the same record, and stored references to it need no rewrite. The one exception is
/// `replace`, which gives a meeting a new ref when the old one is deleted in the change log and the meeting is still there.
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

    /// Refs already read, for a struct that is built again on every access. A ref never changes, so an entry never goes stale.
    package final class Cache: @unchecked Sendable {
        package init() {}

        private let lock = NSLock()
        private var entries: [String: String] = [:]
        private static let limit = 5000

        func get(_ kind: RecordKind, _ key: String) -> String? { lock.withLock { entries["\(kind.rawValue)\u{0}\(key)"] } }

        func set(_ kind: RecordKind, _ refs: [String: String]) {
            lock.withLock {
                if entries.count + refs.count > Self.limit { entries.removeAll() }
                for (key, ref) in refs { entries["\(kind.rawValue)\u{0}\(key)"] = ref }
            }
        }
    }

    private let database: Database
    private let cache: Cache?

    package init(database: Database, cache: Cache? = nil) {
        self.database = database
        self.cache = cache
    }

    /// The ref of one record, created when it has none yet. Nil when the database is unavailable.
    package func ref(_ kind: RecordKind, _ key: String) -> String? {
        if let hit = cache?.get(kind, key) { return hit }
        return refs(kind, [key])[key]
    }

    /// The refs of several records of one kind, created where missing. The refs are read first, and a write opens only for keys that
    /// have none, so listing records that already have refs commits nothing. Only the asked keys are read, so a long list of messages
    /// does not load every ref of its kind.
    package func refs(_ kind: RecordKind, _ keys: [String]) -> [String: String] {
        let wanted = Array(Set(keys))
        guard !wanted.isEmpty else { return [:] }
        var known: [String: String] = [:]
        var missing: [String] = []
        for key in wanted {
            if let hit = cache?.get(kind, key) { known[key] = hit } else { missing.append(key) }
        }
        guard !missing.isEmpty else { return known }
        do {
            let stored = try database.read { db in try Self.select(db, kind, missing) }
            known.merge(stored) { $1 }
            missing.removeAll { stored[$0] != nil }
            if !missing.isEmpty {
                // Another caller may have assigned a key since the read, so the write looks again before it assigns.
                let assigned = try database.write { db -> [String: String] in
                    var found = try Self.select(db, kind, missing)
                    for key in missing where found[key] == nil { found[key] = try Self.assign(db, kind, key) }
                    return found
                }
                known.merge(assigned) { $1 }
            }
            cache?.set(kind, known)
            return known
        } catch {
            NSLog("ironpet: could not assign record ids: \(error.localizedDescription)")
            return [:]
        }
    }

    private static func select(_ db: Database.Connection, _ kind: RecordKind, _ keys: [String]) throws -> [String: String] {
        var found: [String: String] = [:]
        for start in stride(from: 0, to: keys.count, by: 500) {
            let part = Array(keys[start..<min(start + 500, keys.count)])
            let marks = part.map { _ in "?" }.joined(separator: ", ")
            for row in try db.rows("SELECT key, ref FROM record_refs WHERE kind = ? AND key IN (\(marks))", [kind.rawValue] + part) {
                if let key = row[0] as? String, let ref = row[1] as? String { found[key] = ref }
            }
        }
        return found
    }

    /// The ref of one record, created when it has none yet, inside a write that is already open, such as the change log's.
    package static func ref(_ db: Database.Connection, _ kind: RecordKind, _ key: String) throws -> String {
        if let known = try db.rows("SELECT ref FROM record_refs WHERE kind = ? AND key = ?", [kind.rawValue, key]).first?.first as? String {
            return known
        }
        return try assign(db, kind, key)
    }

    /// Drops the ref of a record and assigns it a new one, inside a write that is already open. For a meeting that the change log
    /// deleted under its old ref while it still exists (#1362): a deleted ref is never logged again. The old ref names nothing after this.
    package static func replace(_ db: Database.Connection, _ kind: RecordKind, _ key: String) throws -> String {
        try db.execute("DELETE FROM record_refs WHERE kind = ? AND key = ?", [kind.rawValue, key])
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
