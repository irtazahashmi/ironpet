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

    /// The open items with everything the Inbox shows: sources, link, created time and origin, read from the columns the phone fills from
    /// the change log (migration 661).
    public func entries() async throws -> [InboxEntry] {
        try database.read { db in
            try db.rows("""
                SELECT id, title, due, notes, labels, created, url, sources, meeting, automation, automation_name, waiting_on, source_ref, done_at
                FROM standalone_inbox WHERE done = 0 ORDER BY rowid
                """).compactMap(Self.entry)
        }
    }

    /// A row selected with the columns of `entries()`.
    package static func entry(_ row: [Database.Value]) -> InboxEntry? {
        guard let id = row[0] as? String, let title = row[1] as? String else { return nil }
        func time(_ value: Database.Value) -> Date? { (value as? Double).map { Date(timeIntervalSince1970: $0) } }
        var entry = InboxEntry(id: id, title: title, due: row[2] as? String, notes: row[3] as? String ?? "", labels: InboxLabels.parse(row[4] as? String),
                               created: time(row[5]), url: row[6] as? String, sources: InboxSources.decode(row[7] as? String).map(\.source),
                               meeting: row[8] as? String, automation: row[9] as? String, automationName: row[10] as? String,
                               waitingOn: row[11] as? String, sourceRef: row[12] as? String, doneAt: time(row[13]))
        if entry.sources.isEmpty { entry.sources = InboxSources.fallback(entry) }
        return entry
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

    public func markDone(id: String) async throws { try await markDone(id: id, at: Date()) }

    /// Marks the item done at `time`. A done item stays in the table, so its id is still ignored, and `resolvedToday` and `reopen` find it.
    public func markDone(id: String, at time: Date) async throws {
        try database.write { db in
            try Self.require(id, db)
            try db.execute("UPDATE standalone_inbox SET done = 1, done_at = ? WHERE id = ?", [time.timeIntervalSince1970, id])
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

    /// The items this phone marked done since local midnight, newest first. An item that arrived deleted through sync has no time here
    /// and is not listed, because the phone cannot tell a done item from a removed one.
    public func resolvedToday(now: Date = Date(), calendar: Calendar = .current) async throws -> [InboxResolvedEntry] {
        let start = calendar.startOfDay(for: now).timeIntervalSince1970
        return try database.read { db in
            try db.rows("SELECT id, title, done_at FROM standalone_inbox WHERE done = 1 AND done_at >= ? ORDER BY done_at DESC, rowid DESC", [start])
                .compactMap { row in
                    guard let id = row[0] as? String, let title = row[1] as? String, let at = row[2] as? Double else { return nil }
                    return InboxResolvedEntry(id: id, title: title, resolved: Date(timeIntervalSince1970: at))
                }
        }
    }

    /// Puts an item this phone marked done back in the list under `InboxReopen.id(after:)`, with its title, description, due date, labels,
    /// sources, created time, link and origin. The log gets a new record, because a delete is final in sync, and every field, so the
    /// Mac files it under the origin the item had. The old row stays done and leaves Resolved today. Reopening an item twice gives
    /// back the open item. Throws "This task can't be reopened any more." for an item that is not one this phone marked done.
    @discardableResult
    public func reopen(id: String) async throws -> InboxEntry {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        return try database.write { db in
            guard let old = try db.rows("""
                SELECT id, title, due, notes, labels, created, url, sources, meeting, automation, automation_name, waiting_on, source_ref, done_at
                FROM standalone_inbox WHERE id = ? AND done = 1 AND done_at IS NOT NULL
                """, [id]).first.flatMap(Self.entry) else { throw AgentError(InboxReopen.unavailable) }
            var newID = InboxReopen.id(after: id)
            var hops = 0
            while hops < 8, let state = try db.rows("SELECT done FROM standalone_inbox WHERE id = ?", [newID]).first?.first as? Int64 {
                if state == 0 {
                    try db.execute("UPDATE standalone_inbox SET done_at = NULL WHERE id = ?", [id])
                    return try db.rows("""
                        SELECT id, title, due, notes, labels, created, url, sources, meeting, automation, automation_name, waiting_on, source_ref, done_at
                        FROM standalone_inbox WHERE id = ?
                        """, [newID]).first.flatMap(Self.entry) ?? old
                }
                newID = InboxReopen.id(after: newID)
                hops += 1
            }
            // An item the user filed on the phone has no origin, and the Mac files it as the user's own.
            let own = old.meeting == nil && old.automation == nil
            let automation = own ? "agent:user" : old.automation
            let automationName = own ? "You" : old.automationName
            let created = old.created ?? Date()
            let stored = InboxSources.decode(try db.rows("SELECT sources FROM standalone_inbox WHERE id = ?", [id]).first?.first as? String)
            var sources = stored
            if sources.isEmpty {
                sources = InboxSources.fallback(old).enumerated().map { ($1, "own:\(id)/\($0)") }
            }
            let copied = sources.map { (source: $0.source, entry: InboxReopen.entry($0.entry ?? "own:\(id)", on: newID)) }
            try db.execute("""
                INSERT INTO standalone_inbox(id, title, notes, due, done, labels, sources, url, created, meeting, automation, automation_name,
                                             waiting_on, source_ref)
                VALUES(?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [newID, old.title, old.notes, old.due, old.labels.isEmpty ? nil : InboxLabels.encode(old.labels),
                      InboxSources.encode(copied.map { ($0.source, $0.entry) }), old.url, created.timeIntervalSince1970, old.meeting, automation,
                      automationName, old.waitingOn, old.sourceRef])
            try db.execute("UPDATE standalone_inbox SET done_at = NULL WHERE id = ?", [id])
            var fields: [(String, Database.Value)] = [("title", old.title), ("due", old.due), ("notes", old.notes), ("created", created.timeIntervalSince1970),
                                                      ("url", old.url), ("meeting", old.meeting), ("automation", automation),
                                                      ("automation_name", automationName), ("waiting_on", old.waitingOn), ("source_ref", old.sourceRef)]
            if !old.labels.isEmpty { fields.append(("labels", SyncLog.JSONText(InboxLabels.encode(old.labels)))) }
            let entries = copied.map { (field: "sources", entry: $0.entry, value: InboxSources.json($0.source)) }
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: newID, fields: fields, entries: entries), agent: nil)
            var entry = old
            entry.id = newID; entry.created = created; entry.automation = automation; entry.automationName = automationName
            entry.sources = copied.map(\.source); entry.doneAt = nil
            return entry
        }
    }

    /// Adds an item the user typed in the phone's form. It is the user's, so the log names no agent, as the Mac's does for its own form.
    @discardableResult
    public func addByHand(_ form: InboxForm) async throws -> InboxEntry {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        let values = try form.validated()
        let id = "inbox_" + UUID().uuidString.lowercased()
        return try database.write { db in
            try Self.insert(LocalInboxRecord(id: id, title: values.title, notes: values.notes, due: values.due, labels: values.labels), db, agent: nil)
            return try Self.stored(id, db) ?? InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
        }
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
            // The answer keeps the item's created time, sources, link and origin, so the list does not reorder or lose its Open button.
            return try Self.stored(id, db) ?? InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
        }
    }

    /// The row of `id` with everything `entries()` reads, whether it is open or done.
    package static func stored(_ id: String, _ db: Database.Connection) throws -> InboxEntry? {
        try db.rows("""
            SELECT id, title, due, notes, labels, created, url, sources, meeting, automation, automation_name, waiting_on, source_ref, done_at
            FROM standalone_inbox WHERE id = ?
            """, [id]).first.flatMap(Self.entry)
    }

    private static func require(_ id: String, _ db: Database.Connection) throws {
        guard try StandaloneDatabase.exists(db, "standalone_inbox", id) else { throw AgentError("There is no inbox item with that id.") }
    }

    /// The column value for labels: NULL until a label is first set, as on the Mac, and `[]` once they were cleared.
    package static func storedLabels(_ labels: [String], hadLabels: Bool) -> String? {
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
        try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done, labels, created) VALUES(?, ?, ?, ?, ?, ?, ?)",
                       [record.id, record.title, record.notes, record.due, record.done ? 1 : 0, labels, Date().timeIntervalSince1970])
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: record.id,
                                             fields: fields(.init(title: record.title, notes: record.notes, due: record.due, labels: InboxLabels.clean(record.labels)), hadLabels: false)),
                        agent: agent)
        if record.done { try SyncLog.logDelete(db, SyncLog.inboxItem, record.id, agent: agent) }
    }
}
