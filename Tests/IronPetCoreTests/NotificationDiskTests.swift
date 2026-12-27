import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The notification store keeps its state in memory and does its SQL off the main thread.
@MainActor
final class NotificationDiskTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_774_008_000)

    private func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    private func store(_ database: Database) async -> NotificationStore {
        let store = NotificationStore(database: database, now: { [unowned self] in
            clock = clock.addingTimeInterval(1)
            return clock
        })
        await until { store.isLoaded }
        return store
    }

    private func links(_ i: Int) -> [NotificationLink] {
        [NotificationLink(.url, "https://example.com/\(i)", label: "Page"), NotificationLink(.task, "task-\(i)"), NotificationLink(.thread, "thread-\(i)", label: nil)]
    }

    /// The list as it was before the links came in one query: the rows, then one query per row.
    private func listOneByOne(_ db: Database.Connection) throws -> [NotificationItem] {
        let rows = try db.rows("SELECT id, created, source, type, title, summary, description, read FROM notification_items ORDER BY created DESC, id LIMIT 200")
        return try rows.map { row in
            let links = try db.rows("SELECT kind, ref, label FROM notification_links WHERE notification = ? ORDER BY position", [row[0]]).compactMap { link in
                (link[0] as? String).flatMap(NotificationLink.Kind.init(rawValue:)).map { NotificationLink($0, link[1] as! String, label: link[2] as? String) }
            }
            return NotificationItem(id: row[0] as! String, created: Date(timeIntervalSince1970: row[1] as! Double), source: row[2] as! String,
                                    type: NotificationType(rawValue: row[3] as! String) ?? .other, title: row[4] as! String, summary: row[5] as! String,
                                    description: row[6] as! String, read: (row[7] as? Double).map(Date.init(timeIntervalSince1970:)), links: links)
        }
    }

    // S1
    func testLinksLoadInOneQueryAndTheResultEqualsTheOneByOneList() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = await store(database)
        for i in 0..<300 { store.add(NotificationDraft(source: "s\(i % 5)", title: "N\(i)", links: links(i))) }
        database.waitForPendingWrites()

        var statements: [String] = []
        let counter = LockedList()
        let batched = try database.read { try NotificationDisk($0, onQuery: { counter.append("q") }).list(NotificationStore.Filter()) }
        statements = counter.items
        let reference = try database.read { try self.listOneByOne($0) }
        XCTAssertEqual(batched.count, 200)
        XCTAssertEqual(batched, reference)
        XCTAssertTrue(batched.allSatisfy { $0.links.count == 3 })
        XCTAssertEqual(statements.count, 2, "one query for the rows, one for every link")
    }

    final class LockedList: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ value: String) { lock.lock(); stored.append(value); lock.unlock() }
        var items: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    // S4
    func testABurstOfAddsCountsAtOnceStoresInCallOrderAndLogsEachInItsTransaction() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = await store(database)
        var added: [NotificationItem] = []
        for i in 1...20 {
            added.append(try XCTUnwrap(store.add(NotificationDraft(title: "N\(i)"))))
            XCTAssertEqual(store.unreadCount, i, "the count follows the call at once")
        }
        let listed = await store.list()
        XCTAssertEqual(listed.map(\.id), added.reversed().map(\.id), "newest first is the reverse of call order")
        XCTAssertEqual(store.page.map(\.id), listed.map(\.id))
        let logged = try database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.notification }
        for item in added { XCTAssertTrue(logged.contains { $0.recordID == item.id }, "\(item.title) has its log entry") }
    }

    // S5
    func testMarkAllReadLeavesALaterNotificationUnread() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = await store(database)
        for i in 0..<5 { store.add(NotificationDraft(title: "Old \(i)")) }
        store.markAllRead()
        let fresh = try XCTUnwrap(store.add(NotificationDraft(title: "New")))
        XCTAssertEqual(store.unreadCount, 1)
        let rows = await store.list()
        XCTAssertEqual(rows.filter { $0.read == nil }.map(\.id), [fresh.id], "only the new one is unread on disk")
        XCTAssertEqual(rows.count, 6)
    }

    // S7
    func testANotificationAddedJustBeforeQuitIsThereWhenTheStoreOpensAgain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notif-quit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ironpet.db")
        let first = try Database(path: file, migrations: AppMigrations.all)
        let store = NotificationStore(database: first)
        let item = try XCTUnwrap(store.add(NotificationDraft(title: "Just before quit", links: links(1))))
        await BackgroundIO.waitForAll()

        let reopened = NotificationStore(database: try Database(path: file, migrations: AppMigrations.all))
        let found = await reopened.get(item.id)
        XCTAssertEqual(found?.title, "Just before quit")
        XCTAssertEqual(found?.links, links(1))
    }

    func testSeveralChangesToOneNotificationEndAsTheLastOne() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = await store(database)
        let item = try XCTUnwrap(store.add(NotificationDraft(title: "A")))
        store.markRead(item.id)
        store.markAllRead()
        store.markRead(item.id)
        let fresh = await store.list()
        XCTAssertNotNil(fresh.first?.read)
        XCTAssertEqual(store.unreadCount, 0)
    }

    func testTheStoreIsNotLoadedUntilItsFirstReadFinishes() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let store = NotificationStore(database: database)
        XCTAssertFalse(store.isLoaded)
        await until { store.isLoaded }
        XCTAssertTrue(store.isLoaded)
    }
}
