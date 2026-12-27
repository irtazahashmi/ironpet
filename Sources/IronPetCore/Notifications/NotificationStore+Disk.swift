import Foundation
import IronPetKit

/// The SQL of `NotificationStore`. Every method is synchronous and runs only off the main thread, inside `Database.readInBackground`,
/// `writeInBackground` or `enqueueWrite`. `onQuery` counts the statements a test sends.
package struct NotificationDisk {
    package let db: Database.Connection
    package var onQuery: (() -> Void)?

    package init(_ db: Database.Connection, onQuery: (() -> Void)? = nil) {
        self.db = db
        self.onQuery = onQuery
    }

    /// How many ids one `IN (...)` lists. SQLite's default limit is 999 variables.
    private static let idChunk = 900
    private static let columns = "id, created, source, type, title, summary, description, read"

    private func rows(_ sql: String, _ args: [Database.Value] = []) throws -> [[Database.Value]] {
        onQuery?()
        return try db.rows(sql, args)
    }

    // MARK: Reads

    /// Newest first. Links are filled in with one query for all the rows.
    package func list(_ filter: NotificationStore.Filter) throws -> [NotificationItem] {
        var clauses: [String] = []
        var args: [Database.Value] = []
        if let since = filter.since { clauses.append("created >= ?"); args.append(since.timeIntervalSince1970) }
        if let until = filter.until { clauses.append("created < ?"); args.append(until.timeIntervalSince1970) }
        if let source = filter.source { clauses.append("source = ?"); args.append(source) }
        if let type = filter.type { clauses.append("type = ?"); args.append(type.rawValue) }
        if filter.unreadOnly { clauses.append("read IS NULL") }
        let limit = min(max(filter.limit, 1), 1000)
        let sql = "SELECT \(Self.columns) FROM notification_items"
            + (clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")) + " ORDER BY created DESC, id LIMIT \(limit)"
        return try withLinks(try rows(sql, args).compactMap(Self.item))
    }

    package func get(_ id: String) throws -> NotificationItem? {
        let found = try rows("SELECT \(Self.columns) FROM notification_items WHERE id = ?", [id]).compactMap(Self.item)
        return try withLinks(found).first
    }

    package func sources() throws -> [String] {
        try rows("SELECT DISTINCT source FROM notification_items ORDER BY source").compactMap { $0.first as? String }
    }

    package func unreadCount() throws -> Int {
        (try rows("SELECT COUNT(*) FROM notification_items WHERE read IS NULL").first?.first as? Int64).map(Int.init) ?? 0
    }

    /// What the store keeps in memory: the newest page, the unread count and the sources.
    package func state() throws -> NotificationStore.State {
        NotificationStore.State(page: try list(NotificationStore.Filter()), unread: try unreadCount(), sources: try sources())
    }

    private func withLinks(_ items: [NotificationItem]) throws -> [NotificationItem] {
        guard !items.isEmpty else { return items }
        var links: [String: [NotificationLink]] = [:]
        for start in stride(from: 0, to: items.count, by: Self.idChunk) {
            let ids = items[start..<min(start + Self.idChunk, items.count)].map(\.id)
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            let found = try rows("SELECT notification, kind, ref, label FROM notification_links WHERE notification IN (\(marks)) ORDER BY notification, position",
                                 ids.map { $0 as Database.Value })
            for row in found {
                guard let id = row[0] as? String, let kind = (row[1] as? String).flatMap(NotificationLink.Kind.init(rawValue:)),
                      let ref = row[2] as? String else { continue }
                links[id, default: []].append(NotificationLink(kind, ref, label: row[3] as? String))
            }
        }
        return items.map { item in
            var item = item
            item.links = links[item.id] ?? []
            return item
        }
    }

    private static func item(_ row: [Database.Value]) -> NotificationItem? {
        guard let id = row[0] as? String, let created = row[1] as? Double, let source = row[2] as? String, let type = row[3] as? String,
              let title = row[4] as? String, let summary = row[5] as? String, let description = row[6] as? String else { return nil }
        return NotificationItem(id: id, created: Date(timeIntervalSince1970: created), source: source,
                                type: NotificationType(rawValue: type) ?? .other, title: title, summary: summary, description: description,
                                read: (row[7] as? Double).map(Date.init(timeIntervalSince1970:)), links: [])
    }

    // MARK: Writes

    /// The row, its links and its change log entry. The caller runs it inside one transaction.
    package func insert(_ item: NotificationItem, agent: AgentID) throws {
        try db.execute("INSERT INTO notification_items(id, created, source, type, title, summary, description, read, node_id, agent_id) VALUES(?, ?, ?, ?, ?, ?, ?, NULL, ?, ?)",
                       [item.id, item.created.timeIntervalSince1970, item.source, item.type.rawValue, item.title, item.summary, item.description]
                       + Provenance.current(db, agent: agent).columns)
        for (position, link) in item.links.enumerated() {
            try db.execute("INSERT INTO notification_links(notification, position, kind, ref, label) VALUES(?, ?, ?, ?, ?)",
                           [item.id, position, link.kind.rawValue, link.ref, link.label])
        }
        try SyncLog.record(db, agent: agent, now: item.created)
    }

    /// Marking read is the user's, in the app or on a bubble: the change log names no agent.
    package func markRead(_ id: String, at date: Date) throws {
        guard try !rows("SELECT 1 FROM notification_items WHERE id = ? AND read IS NULL", [id]).isEmpty else { return }
        try db.execute("UPDATE notification_items SET read = ? WHERE id = ?", [date.timeIntervalSince1970, id])
        try SyncLog.record(db, agent: nil, now: date)
    }

    package func markAllRead(at date: Date) throws {
        try db.execute("UPDATE notification_items SET read = ? WHERE read IS NULL", [date.timeIntervalSince1970])
        try SyncLog.record(db, agent: nil, now: date)
    }

    /// Deletes the rows older than `cutoff` and returns how many there were.
    package func prune(before cutoff: Date, now: Date) throws -> Int {
        let expired = (try rows("SELECT COUNT(*) FROM notification_items WHERE created < ?", [cutoff.timeIntervalSince1970]).first?.first as? Int64) ?? 0
        try db.execute("DELETE FROM notification_links WHERE notification IN (SELECT id FROM notification_items WHERE created < ?)", [cutoff.timeIntervalSince1970])
        try db.execute("DELETE FROM notification_items WHERE created < ?", [cutoff.timeIntervalSince1970])
        try SyncLog.record(db, now: now)
        return Int(expired)
    }
}
