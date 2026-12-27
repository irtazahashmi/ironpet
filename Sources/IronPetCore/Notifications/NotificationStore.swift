import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// Every bubble ironpet shows, kept in `ironpet.db` (`notification_items`, `notification_links`) so the Notifications section can
/// show the full text later. The description lives in the row itself, so a long report needs no file. Notifications are never
/// deleted by the user; rows older than `retention` are pruned at launch and once a day.
@MainActor
package final class NotificationStore {
    /// Fires before `unreadCount` or `revision` change.
    package let changes = ChangeSignal()

    package nonisolated static let retention: TimeInterval = 90 * 86_400

    package nonisolated static let migrations: [Database.Migration] = [
        .init(530, "notifications: items and links", sql: """
            CREATE TABLE notification_items(id TEXT PRIMARY KEY, created REAL NOT NULL, source TEXT NOT NULL, type TEXT NOT NULL,
                                            title TEXT NOT NULL, summary TEXT NOT NULL, description TEXT NOT NULL, read REAL) WITHOUT ROWID;
            CREATE INDEX notification_items_by_time ON notification_items(created);
            CREATE TABLE notification_links(notification TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL, ref TEXT NOT NULL,
                                            label TEXT, PRIMARY KEY(notification, position)) WITHOUT ROWID;
            """),
        // Which install and which agent raised a notification. Old rows keep both columns empty.
        .init(555, "notifications: node and agent on every item", sql: """
            ALTER TABLE notification_items ADD COLUMN node_id TEXT;
            ALTER TABLE notification_items ADD COLUMN agent_id TEXT;
            """),
    ]

    /// What the store keeps in memory: the newest page with its links, how many rows are unread in all, and the sources.
    package struct State: Sendable, Equatable {
        package var page: [NotificationItem] = []
        package var unread = 0
        package var sources: [String] = []
    }

    /// How many are unread. Drives the sidebar badge. Kept in memory: `add` and the mark functions change it at once and each
    /// background reload corrects it.
    package private(set) var unreadCount = 0 { willSet { changes.send() } }
    /// Changes whenever a row is added or marked read, so a view knows to read the list again.
    package private(set) var revision = 0 { willSet { changes.send() } }

    /// Where changes are published. `IronPetAPI` sets it.
    package var events: APIEventBus?

    private let database: Database
    private let now: () -> Date
    private var lastPrune = Date.distantPast
    private let snapshot = LoadedSnapshot(initial: State())
    /// True while this store changes the snapshot itself, so `onChange` can tell that apart from a finished reload.
    private var changing = false
    /// The state the views and dashboards were last told about.
    private var published = State()

    /// The public ids of the notifications (`notif_…`), kept in the same database.
    package var records: RecordRefs { RecordRefs(database: database) }

    /// Starts a background load and a background prune. Neither blocks.
    package init(database: Database, now: @escaping () -> Date = Date.init) {
        self.database = database
        self.now = now
        snapshot.onChange = { [weak self] in self?.snapshotChanged() }
        reload()
        prune()
    }

    /// False until the first background load has finished. Until then `page`, `unreadCount` and `knownSources` are empty.
    package var isLoaded: Bool { snapshot.isLoaded }

    /// The newest 200 notifications with their links, as of the last load and every change since. What a dashboard reads.
    package var page: [NotificationItem] { snapshot.value.page }

    /// The sources in memory. Empty until `isLoaded`.
    package var knownSources: [String] { snapshot.value.sources }

    package struct Filter: Equatable, Sendable {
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

    /// The agent that owns an automation, by id. A notification an automation raised is stamped with it in the change log.
    package var owner: ((String) -> AgentID?)?

    private static let pageSize = 200

    private func change(_ mutate: (inout State) -> Void) {
        changing = true
        snapshot.change(mutate)
        changing = false
    }

    private func snapshotChanged() {
        unreadCount = snapshot.value.unread
        revision += 1
        // A finished reload that brought something new is news to the views and the dashboards. A change this store made publishes
        // its own event, and a reload that finds what the store already holds publishes none.
        let known = published
        published = snapshot.value
        if !changing && snapshot.value != known { events?.publish(.notificationsChanged, id: nil) }
    }

    /// Whether `a` comes before `b` in the list: newest first, then by id.
    private static func before(_ a: NotificationItem, _ b: NotificationItem) -> Bool {
        a.created != b.created ? a.created > b.created : a.id < b.id
    }

    /// Stores a notification and returns it. The count and the page change at once; the row and its change log entry commit later,
    /// in call order, in one transaction. A write the database refuses is logged and the next reload drops the notification.
    @discardableResult
    package func add(_ draft: NotificationDraft) -> NotificationItem? {
        if now().timeIntervalSince(lastPrune) > 86_400 { prune() }
        let title = String(draft.title.prefix(NotificationDraft.maxTitle))
        let description = NotificationDraft.capped(draft.description)
        let summary = String((draft.summary.isEmpty ? NotificationDraft.summary(of: description.isEmpty ? title : description) : draft.summary)
            .prefix(NotificationDraft.maxSummary))
        let item = NotificationItem(id: UUID().uuidString, created: now(), source: draft.source, type: draft.type, title: title,
                                    summary: summary, description: description, read: nil,
                                    links: Array(draft.links.prefix(NotificationLink.maxLinks)))
        let agent = draft.agent ?? owner?(draft.source) ?? .default
        let failed = reloadAfterChange()
        database.enqueueWrite({ db in try NotificationDisk(db).insert(item, agent: agent) }, onError: { error in
            NSLog("ironpet: notification not stored: \(error.localizedDescription)")
            failed()
        })
        change { state in
            let index = state.page.firstIndex { !Self.before($0, item) } ?? state.page.count
            state.page.insert(item, at: index)
            if state.page.count > Self.pageSize { state.page.removeLast() }
            state.unread += 1
            if !state.sources.contains(item.source) { state.sources = (state.sources + [item.source]).sorted() }
        }
        events?.publish(.notificationsChanged, id: item.id)
        return item
    }

    /// Reads from the database in the background, after every write queued before the call. Newest first. Links are filled in.
    package func list(_ filter: Filter = Filter()) async -> [NotificationItem] {
        (try? await database.readInBackground { db in try NotificationDisk(db).list(filter) }) ?? []
    }

    package func get(_ id: String) async -> NotificationItem? {
        // The page answers for the newest rows without a read.
        if let item = snapshot.value.page.first(where: { $0.id == id }) { return item }
        return (try? await database.readInBackground { db in try NotificationDisk(db).get(id) }) ?? nil
    }

    /// The automations that have notifications, for the source filter.
    package func sources() async -> [String] {
        if snapshot.isLoaded { return snapshot.value.sources }
        return (try? await database.readInBackground { db in try NotificationDisk(db).sources() }) ?? []
    }

    /// Marking read is the user's, in the app or on a bubble: the change log names no agent. An id that no row has does nothing.
    package func markRead(_ id: String) {
        let at = now()
        var inPage = false, wasUnread = false
        change { state in
            guard let index = state.page.firstIndex(where: { $0.id == id }) else { return }
            inPage = true
            guard state.page[index].read == nil else { return }
            wasUnread = true
            state.page[index].read = at
            state.unread -= 1
        }
        // A row in the page that is read already has nothing to change.
        if inPage && !wasUnread { return }
        database.enqueueWrite({ db in try NotificationDisk(db).markRead(id, at: at) }, onError: Self.logFailure)
        // A row past the page is not in memory: the count comes from the database.
        if !inPage { reload() }
        events?.publish(.notificationsChanged, id: id)
    }

    package func markAllRead() {
        let at = now()
        change { state in
            for index in state.page.indices where state.page[index].read == nil { state.page[index].read = at }
            state.unread = 0
        }
        database.enqueueWrite({ db in try NotificationDisk(db).markAllRead(at: at) }, onError: Self.logFailure)
        events?.publish(.notificationsChanged, id: nil)
    }

    /// Deletes rows past the retention in the background. Runs at launch and at most once a day after that.
    package func prune() {
        lastPrune = now()
        let cutoff = lastPrune.addingTimeInterval(-Self.retention)
        let at = lastPrune
        let changed = reloadAfterChange()
        database.enqueueWrite({ db in
            if try NotificationDisk(db).prune(before: cutoff, now: at) > 0 { changed() }
        }, onError: Self.logFailure)
    }

    /// Reads the page, the count and the sources again in the background, after sync wrote the table. Views and dashboards hear of
    /// it when it arrives.
    package func reload() {
        let database = database
        snapshot.reload { try await database.readInBackground { db in try NotificationDisk(db).state() } }
    }

    private static let logFailure: @Sendable (Error) -> Void = { NSLog("ironpet: a notification change was not stored: \($0.localizedDescription)") }

    /// A closure the write queue calls, which reloads on the main actor. It holds the store weakly.
    private func reloadAfterChange() -> @Sendable () -> Void {
        { [weak self] in Task { @MainActor in self?.reload() } }
    }
}

#if canImport(Combine)

extension NotificationStore: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
