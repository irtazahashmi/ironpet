import Foundation

/// One inbox item on a phone that has no Mac.
public struct LocalInboxRecord: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var notes: String
    public var due: String?
    public var done: Bool

    public init(id: String, title: String, notes: String = "", due: String? = nil, done: Bool = false) {
        self.id = id; self.title = title; self.notes = notes; self.due = due; self.done = done
    }
}

/// The inbox of a standalone phone, in `StandaloneDatabase`. It is the `InboxRemote` the agent's inbox sends to, so an item the agent adds
/// lands here at once and the same tools work with and without a Mac.
///
/// Each item is an `inbox_item` record in the change log, with the title, due date and notes the Mac's item has. Done and removed both take
/// the item off the list, as on the Mac, so both log a `delete` with a tombstone. A done item stays in the table so its id is still ignored.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalInboxRemote: InboxRemote, @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    public func items() async throws -> [InboxEntry] {
        try database.read { db in
            try db.rows("SELECT id, title, due, notes FROM standalone_inbox WHERE done = 0 ORDER BY rowid").compactMap { row in
                guard let id = row[0] as? String, let title = row[1] as? String else { return nil }
                return InboxEntry(id: id, title: title, due: row[2] as? String, notes: row[3] as? String ?? "")
            }
        }
    }

    /// An id already stored is ignored, as the Mac does.
    /// Throws when the database runs on memory only, so the item stays in the queue instead of being lost at the next launch.
    public func deliver(_ item: QueuedInboxItem) async throws {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        try database.write { db in
            guard try !StandaloneDatabase.exists(db, "standalone_inbox", item.id) else { return }
            try Self.insert(LocalInboxRecord(id: item.id, title: item.title, notes: item.notes, due: item.due), db)
        }
    }

    public func markDone(id: String) async throws {
        try database.write { db in
            try Self.require(id, db)
            try db.execute("UPDATE standalone_inbox SET done = 1 WHERE id = ?", [id])
            try SyncLog.logDelete(db, SyncLog.inboxItem, id, agent: .default)
        }
    }

    public func remove(id: String, note: String?) async throws {
        try database.write { db in
            try Self.require(id, db)
            try db.execute("DELETE FROM standalone_inbox WHERE id = ?", [id])
            try SyncLog.logDelete(db, SyncLog.inboxItem, id, agent: .default)
        }
    }

    private static func require(_ id: String, _ db: Database.Connection) throws {
        guard try StandaloneDatabase.exists(db, "standalone_inbox", id) else { throw AgentError("There is no inbox item with that id.") }
    }

    /// Stores a new item and logs it. An item imported as done is stored and logged as deleted.
    static func insert(_ record: LocalInboxRecord, _ db: Database.Connection) throws {
        try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done) VALUES(?, ?, ?, ?, ?)",
                       [record.id, record.title, record.notes, record.due, record.done ? 1 : 0])
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: record.id,
                                             fields: [("title", record.title), ("due", record.due), ("notes", record.notes)]), agent: .default)
        if record.done { try SyncLog.logDelete(db, SyncLog.inboxItem, record.id, agent: .default) }
    }
}
