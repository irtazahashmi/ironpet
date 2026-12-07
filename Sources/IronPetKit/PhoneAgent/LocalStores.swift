import Foundation

/// One inbox item on a phone that has no Mac.
public struct LocalInboxRecord: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var notes: String
    public var due: String?
    public var done: Bool
    public var labels: [String]

    public init(id: String, title: String, notes: String = "", due: String? = nil, done: Bool = false, labels: [String] = []) {
        self.id = id; self.title = title; self.notes = notes; self.due = due; self.done = done; self.labels = labels
    }

    // The JSON file the phone wrote before labels existed has no `labels` key.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        notes = try c.decode(String.self, forKey: .notes)
        due = try c.decodeIfPresent(String.self, forKey: .due)
        done = try c.decode(Bool.self, forKey: .done)
        labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
    }
}

/// The inbox of a standalone phone, in `StandaloneDatabase`. It is the `InboxRemote` the agent's inbox sends to, so an item the agent adds
/// lands here at once and the same tools work with and without a Mac.
///
/// Each item is an `inbox_item` record in the change log, with the title, due date, notes and labels the Mac's item has. Done and removed both take
/// the item off the list, as on the Mac, so both log a `delete` with a tombstone. A done item stays in the table so its id is still ignored.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalInboxRemote: InboxRemote, @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    public func items() async throws -> [InboxEntry] {
        try database.read { db in
            try db.rows("SELECT id, title, due, notes, labels FROM standalone_inbox WHERE done = 0 ORDER BY rowid").compactMap { row in
                guard let id = row[0] as? String, let title = row[1] as? String else { return nil }
                return InboxEntry(id: id, title: title, due: row[2] as? String, notes: row[3] as? String ?? "", labels: InboxLabels.parse(row[4] as? String))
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

    /// Adds an item the user typed in the phone's form. It is the user's, so the log names no agent, as the Mac's does for its own form.
    @discardableResult
    public func addByHand(_ form: InboxForm) async throws -> InboxEntry {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        let values = try form.validated()
        let id = "inbox_" + UUID().uuidString.lowercased()
        try database.write { db in
            try Self.insert(LocalInboxRecord(id: id, title: values.title, notes: values.notes, due: values.due, labels: values.labels), db, agent: nil)
        }
        return InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
    }

    /// Replaces an open item's title, description, due date and labels with what the form holds, and logs the fields that changed so
    /// the next sync takes them to the Mac. The item stays where it is in the list. A done or removed item is not editable.
    @discardableResult
    public func edit(id: String, _ form: InboxForm) async throws -> InboxEntry {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        return try database.write { db in
            guard let row = try db.rows("SELECT due, labels FROM standalone_inbox WHERE id = ? AND done = 0", [id]).first else {
                throw AgentError("There is no open inbox item with that id.")
            }
            let values = try form.validated(keepingDue: row[0] as? String)
            let hadLabels = row[1] != nil
            try db.execute("UPDATE standalone_inbox SET title = ?, notes = ?, due = ?, labels = ? WHERE id = ?",
                           [values.title, values.notes, values.due, Self.storedLabels(values.labels, hadLabels: hadLabels), id])
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: id, fields: Self.fields(values, hadLabels: hadLabels)), agent: nil)
            return InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
        }
    }

    private static func require(_ id: String, _ db: Database.Connection) throws {
        guard try StandaloneDatabase.exists(db, "standalone_inbox", id) else { throw AgentError("There is no inbox item with that id.") }
    }

    /// The column value for labels: NULL until a label is first set, as on the Mac, and `[]` once they were cleared.
    private static func storedLabels(_ labels: [String], hadLabels: Bool) -> String? {
        labels.isEmpty && !hadLabels ? nil : InboxLabels.encode(labels)
    }

    private static func fields(_ values: InboxForm.Values, hadLabels: Bool) -> [(String, Database.Value)] {
        var fields: [(String, Database.Value)] = [("title", values.title), ("due", values.due), ("notes", values.notes)]
        if !values.labels.isEmpty || hadLabels { fields.append(("labels", SyncLog.JSONText(InboxLabels.encode(values.labels)))) }
        return fields
    }

    /// Stores a new item and logs it. An item imported as done is stored and logged as deleted.
    static func insert(_ record: LocalInboxRecord, _ db: Database.Connection, agent: AgentID? = .default) throws {
        let labels = Self.storedLabels(InboxLabels.clean(record.labels), hadLabels: false)
        try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done, labels) VALUES(?, ?, ?, ?, ?, ?)",
                       [record.id, record.title, record.notes, record.due, record.done ? 1 : 0, labels])
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: record.id,
                                             fields: fields(.init(title: record.title, notes: record.notes, due: record.due, labels: InboxLabels.clean(record.labels)), hadLabels: false)),
                        agent: agent)
        if record.done { try SyncLog.logDelete(db, SyncLog.inboxItem, record.id, agent: agent) }
    }
}
