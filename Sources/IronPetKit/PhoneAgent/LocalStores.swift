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

/// One page of the standalone phone's memory.
public struct LocalMemoryPage: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String

    public init(id: String, title: String, body: String) { self.id = id; self.title = title; self.body = body }
}

/// The memory of a standalone phone: pages the agent writes and reads on the phone, in `StandaloneDatabase`. It stays when the phone later
/// connects to a Mac.
///
/// Each page is a `memory_page` record in the change log with `title` and `body` fields. The Mac's memory is pages of short claims
/// (`memory_entity`), which a page of free text does not map to, so step 2 decides how the two meet.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalMemory: PhoneMemoryHost, @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    private func pages() throws -> [LocalMemoryPage] {
        try database.read { db in
            try db.rows("SELECT id, title, body FROM standalone_memory ORDER BY rowid").compactMap { row in
                guard let id = row[0] as? String, let title = row[1] as? String, let body = row[2] as? String else { return nil }
                return LocalMemoryPage(id: id, title: title, body: body)
            }
        }
    }

    public func search(_ query: String) async throws -> String {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let scored = try pages().compactMap { page -> (LocalMemoryPage, Int)? in
            let text = (page.title + " " + page.body).lowercased()
            let hits = words.filter { text.contains($0) }.count
            return hits == 0 ? nil : (page, hits)
        }.sorted { $0.1 > $1.1 }.prefix(8)
        guard !scored.isEmpty else { return "Nothing in memory matches." }
        return scored.map { "\($0.0.id): \($0.0.title)" }.joined(separator: "\n")
    }

    public func page(_ id: String) async throws -> String {
        guard let page = try pages().first(where: { $0.id == id }) else { throw AgentError("There is no memory page with that id.") }
        return "# \(page.title)\n\n\(page.body)"
    }

    /// Saves a page. An existing title is replaced, so the agent updates a page instead of adding a second copy. Returns the page's id, or
    /// an empty string when the database refused the write or runs on memory only, where the page would be gone at the next launch.
    public func write(title: String, body: String) -> String {
        if let reason = database.unavailableReason {
            NSLog("ironpet: cannot save a memory page: \(reason)")
            return ""
        }
        do {
            return try database.write { db in
                let existing = try db.rows("SELECT id, title FROM standalone_memory ORDER BY rowid").first { row in
                    (row[1] as? String)?.caseInsensitiveCompare(title) == .orderedSame
                }
                if let row = existing, let id = row[0] as? String, let stored = row[1] as? String {
                    try db.execute("UPDATE standalone_memory SET body = ? WHERE id = ?", [body, id])
                    try Self.log(LocalMemoryPage(id: id, title: stored, body: body), db)
                    return id
                }
                let page = LocalMemoryPage(id: "page-" + UUID().uuidString.lowercased().prefix(8), title: title, body: body)
                try Self.insert(page, db)
                return page.id
            }
        } catch {
            NSLog("ironpet: cannot save a memory page: \(error.localizedDescription)")
            return ""
        }
    }

    /// Deletes a page and logs its delete with a tombstone.
    public func delete(id: String) throws {
        try database.write { db in
            guard try StandaloneDatabase.exists(db, "standalone_memory", id) else { throw AgentError("There is no memory page with that id.") }
            try db.execute("DELETE FROM standalone_memory WHERE id = ?", [id])
            try SyncLog.logDelete(db, SyncLog.memoryPage, id, agent: .default)
        }
    }

    static func insert(_ page: LocalMemoryPage, _ db: Database.Connection) throws {
        try db.execute("INSERT INTO standalone_memory(id, title, body) VALUES(?, ?, ?)", [page.id, page.title, page.body])
        try log(page, db)
    }

    private static func log(_ page: LocalMemoryPage, _ db: Database.Connection) throws {
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.memoryPage, id: page.id, fields: [("title", page.title), ("body", page.body)]),
                        agent: .default)
    }
}

/// `memory_write`: only a standalone phone has it, because only there the phone owns the memory.
public struct MemoryWriteTool: AgentTool {
    let memory: LocalMemory
    public init(_ memory: LocalMemory) { self.memory = memory }
    public var name: String { "memory_write" }
    public var detail: String { "Save a fact worth keeping about the user, a person or a project as a memory page. A page with the same title is replaced." }
    public var schema: [String: AgentJSON] {
        Self.objectSchema(["title": Self.property("string", "A short page title"), "body": Self.property("string", "The text to keep")], required: ["title", "body"])
    }
    public func run(_ arguments: [String: Any]) async throws -> String {
        let title = try AgentArguments.required(arguments, "title")
        let body = try AgentArguments.required(arguments, "body")
        let id = memory.write(title: title, body: body)
        guard !id.isEmpty else { throw AgentError("The page could not be saved on the phone.") }
        return "Saved as \(id)."
    }
}
