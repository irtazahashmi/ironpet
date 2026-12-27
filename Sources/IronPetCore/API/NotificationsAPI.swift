import Foundation
#if canImport(Combine)
import Combine
#endif

/// Which notifications `NotificationsAPI.list` returns. Every field narrows the list; the default is the newest 200.
package struct ListNotificationsRequest: Codable, Equatable {
    package init(
        since: Date? = nil,
        until: Date? = nil,
        source: String? = nil,
        type: NotificationType? = nil,
        unreadOnly: Bool = false,
        limit: Int = 200
    ) {
        self.since = since
        self.until = until
        self.source = source
        self.type = type
        self.unreadOnly = unreadOnly
        self.limit = limit
    }

    package var since: Date?
    package var until: Date?
    package var source: String?
    package var type: NotificationType?
    package var unreadOnly = false
    package var limit = 200
}

/// The notifications that match, newest first, and how many are unread in all (not only among the matches).
package struct NotificationList: Codable, Equatable {
    package init(notifications: [NotificationItem], unread: Int) {
        self.notifications = notifications
        self.unread = unread
    }

    package var notifications: [NotificationItem]
    package var unread: Int
}

/// The notification history: every bubble ironpet showed, with its full text and links. Clients read it and set read state here.
/// Notifications are created by the owners that show a bubble (`Announcer`, `AutomationService`), not by a client.
@MainActor
package final class NotificationsAPI {
    /// Fires before anything this API reads changes.
    package let changes = ChangeSignal()
    private let store: NotificationStore

    /// Reads the count again and tells views, after sync wrote the table.
    package func reload() { store.reload() }
    private var forwarding: [ChangeToken] = []

    package init(store: NotificationStore) {
        self.store = store
        forwarding = [
            store.changes.observe { [weak self] in self?.changes.send() },
        ]
    }

    /// The public ids of notifications, created on first use.
    package func refs(_ ids: [String]) -> [String: String] { store.records.refs(.notif, ids) }

    /// A history that holds nothing, for a view that is not shown yet.
    package static func empty() -> NotificationsAPI {
        NotificationsAPI(store: NotificationStore(database: Database.open(path: nil, migrations: NotificationStore.migrations).database))
    }

    package var unreadCount: Int { store.unreadCount }

    /// False until the first background load has finished.
    package var isLoaded: Bool { store.isLoaded }

    /// The newest notifications as they are in memory, with their links. What a dashboard script reads. Empty until `isLoaded`.
    package var newest: [NotificationItem] { store.page }

    /// Reads in the background, after every notification added before the call. `unread` counts all rows, not only the matches.
    package func list(_ request: ListNotificationsRequest = ListNotificationsRequest()) async -> NotificationList {
        let filter = NotificationStore.Filter(since: request.since, until: request.until, source: request.source, type: request.type,
                                              unreadOnly: request.unreadOnly, limit: request.limit)
        let items = await store.list(filter)
        return NotificationList(notifications: items, unread: store.unreadCount)
    }

    /// One notification with its full description and links.
    package func get(_ id: String) async throws -> NotificationItem {
        guard let item = await store.get(id) else { throw APIError.notFound("no notification with id \(id)") }
        return item
    }

    /// The sources that have notifications: automation ids, and `system`.
    package func sources() async -> [String] { await store.sources() }

    package func markRead(_ id: String) async throws {
        guard await store.get(id) != nil else { throw APIError.notFound("no notification with id \(id)") }
        store.markRead(id)
    }

    /// Marks a notification the caller has just shown. An id that no row has does nothing.
    package func markShownRead(_ id: String) { store.markRead(id) }

    package func markAllRead() { store.markAllRead() }

    /// Stores a notification as an owner that shows a bubble does. For `/test/bench/*`, which fills the history for a measurement.
    @discardableResult
    package func add(_ draft: NotificationDraft) -> NotificationItem? { store.add(draft) }
}

#if canImport(Combine)

extension NotificationsAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
