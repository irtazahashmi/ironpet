import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// The notification paths a busy Mac runs do no database call on the main thread.
@MainActor
final class NotificationOffMainTests: XCTestCase {
    private func store() async -> NotificationStore {
        let store = NotificationStore(database: APITestSupport.memoryDatabase())
        await notificationsUntil { store.isLoaded }
        return store
    }

    private func seed(_ store: NotificationStore, _ count: Int) {
        for i in 0..<count {
            store.add(NotificationDraft(source: "s\(i % 4)", title: "N\(i)", links: [NotificationLink(.task, "t\(i)")]))
        }
    }

    // S2
    func testABurstOfAddsTellsTheDashboardOnceAndItSeesEveryNotification() async throws {
        let store = await store()
        let events = APIEventBus()
        let api = APITestSupport.makeAPI(events: events, notifications: store)
        let script = """
            export default class extends Dashboard {
              render() { return Column([Text(String(ironpet.notifications().length))]); }
            }
            """
        _ = try api.dashboards.create(CreateDashboardRequest(id: "board", title: "Board", capabilities: .init(read: ["notifications"]), script: script))
        try api.dashboards.approve("board")
        var signals = 0
        let token = api.dashboards.viewChanges("board").observe { signals += 1 }
        defer { token.cancel() }

        seed(store, 200)
        XCTAssertEqual(signals, 0, "nothing is told inside the turn that added")
        await notificationsUntil { signals > 0 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(signals, 1, "one change for the whole burst")
        XCTAssertEqual(api.notifications.newest.count, 200, "the page holds every notification of the burst")
        let view = try await api.dashboards.view("board", session: DashboardsAPI.remoteSession)
        XCTAssertEqual(view.root?.children?.first?.text, String(DashboardSnapshots.maxItems), "a script reads up to the dashboard limit")
    }

    // S3
    func testReloadAfterAChangeEventDoesNoDatabaseCallOnTheMainThread() async throws {
        let store = await store()
        seed(store, 300)
        let api = NotificationsAPI(store: store)
        let events = APIEventBus()
        store.events = events
        let model = NotificationsModel(api: api, events: events)
        await notificationsUntil { model.isLoaded }
        let calls = await MainThreadIOProbe.record {
            model.reload()
            await notificationsUntil { model.items.count == 200 }
            // The event from the store makes the model reload by itself.
            store.markAllRead()
            await notificationsUntil { model.unread == 0 && model.items.allSatisfy { $0.read != nil } }
            XCTAssertEqual(model.unread, 0)
            store.reload()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertEqual(calls.map(\.description), [], "no database call on the main thread")
        XCTAssertEqual(model.items.count, 200)
    }

    // S6
    func testTheModelShowsLoadingNotEmptyBeforeItsFirstLoad() async throws {
        let store = NotificationStore(database: APITestSupport.memoryDatabase())
        let model = NotificationsModel(api: NotificationsAPI(store: store))
        XCTAssertFalse(model.isLoaded)
        XCTAssertFalse(model.showsEmptyState, "not loaded is not empty")
        await notificationsUntil { model.isLoaded }
        XCTAssertTrue(model.showsEmptyState)
    }

    // S8
    func testTheListRoutesAnswerWithoutAMainThreadDatabaseCall() async throws {
        let store = await store()
        seed(store, 50)
        let api = APITestSupport.makeAPI(notifications: store)
        let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: true)
        let dispatcher = RPCDispatcher(api: api)
        var rpcCount = 0, hostCount = 0
        let calls = await MainThreadIOProbe.record {
            let object: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "notifications.list", "params": ["limit": 20, "unreadOnly": false]]
            let raw = await dispatcher.handle(line: try! JSONSerialization.data(withJSONObject: object),
                                              connection: RPCConnection(deviceID: "test", name: "test", kind: .cli, connection: .inProcess))
            let answer = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
            rpcCount = ((answer["result"] as? [String: Any])?["notifications"] as? [Any])?.count ?? -1
            let listed = try! await host.notificationList(type: nil, source: nil)
            hostCount = (listed["notifications"] as? [Any])?.count ?? -1
        }
        XCTAssertEqual(calls.map(\.description), [])
        XCTAssertEqual(rpcCount, 20)
        XCTAssertEqual(hostCount, 50)
    }
}
