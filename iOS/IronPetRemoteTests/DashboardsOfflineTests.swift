import IronPetKit
import XCTest
@testable import IronPetRemote

/// #706: with the Mac off, the Dashboards screen lists the dashboards the phone synced and an open one shows the Mac's last view,
/// read-only. Nothing is sent on a tap. When the Mac answers again, the live view replaces the copy.
@MainActor
final class DashboardsOfflineTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!
    private var server: MockIronPetServer!

    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0
    private let rendered = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let name = "dashboards-offline-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        server = MockIronPetServer()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func change(_ id: String, _ field: String, _ value: String) -> Change {
        sequence += 1
        return Change(id: Change.id(node: mac, sequence: sequence), recordType: "dashboard", recordID: id, field: field, op: .set, value: value,
                      version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: mac), nodeID: mac, agentID: "\(mac)/agent_default")
    }

    /// A string as the JSON text a change carries.
    private func json(_ text: String) throws -> String { String(data: try JSONEncoder().encode(text), encoding: .utf8) ?? "null" }

    private func tree(_ text: String) -> DashboardNode {
        DashboardNode(type: "column", children: [DashboardNode(type: "text", text: text), DashboardNode(type: "button", label: "Go", action: "go")])
    }

    /// A phone that has synced one dashboard, with the view the Mac last rendered.
    private func syncedPhone(view: DashboardNode?) throws -> StandaloneAgentModel {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        var batch = [change("work", "title", #""Work""#), change("work", "icon", #""chart.bar""#), change("work", "color", #""green""#),
                     change("work", "count", "false")]
        if let view {
            batch.append(change("work", "view", try json(String(data: JSONEncoder().encode(view), encoding: .utf8) ?? "")))
            batch.append(change("work", "viewed_at", try json(ISO8601DateFormatter().string(from: rendered))))
        }
        try agent.database.apply(batch)
        return agent
    }

    /// Nothing listens on port 9, so every request fails to connect, as when the Mac is off.
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    // MARK: S1

    func testTheListShowsTheSyncedDashboardsWhenNoComputerIsReachable() async throws {
        let agent = try syncedPhone(view: tree("Build is green"))
        let model = DashboardsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        model.local = LocalDashboards(database: agent.database)
        await model.reload()
        XCTAssertTrue(model.showsLocal)
        XCTAssertEqual(model.dashboards.map(\.title), ["Work"])
        XCTAssertEqual(model.dashboards.first?.icon, "chart.bar")
        XCTAssertTrue(model.loaded)
    }

    /// The phone's tabs list and open dashboards from the copy alone, with the Mac reachable or not (#927).
    func testTheTabsOfThePhoneReadOnlyTheSyncedCopy() async throws {
        let agent = try syncedPhone(view: tree("Build is green"))
        let list = DashboardsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        list.local = LocalDashboards(database: agent.database)
        list.localOnly = true
        await list.reload()
        XCTAssertEqual(list.dashboards.map(\.title), ["Work"])
        XCTAssertTrue(list.showsLocal)
        XCTAssertNil(list.lastError, "the list never asked a Mac")
        let one = DashboardViewModel(id: "work", client: unreachable, events: NoEvents(), onUnauthorized: {})
        one.local = LocalDashboards(database: agent.database)
        one.localOnly = true
        await one.reload()
        XCTAssertNotNil(one.view)
        XCTAssertTrue(one.showsLocal)
        XCTAssertNil(one.lastError)
    }

    func testWithoutASyncedCopyTheListStaysEmptyWhenTheMacIsOff() async throws {
        let model = DashboardsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        await model.reload()
        XCTAssertFalse(model.showsLocal)
        XCTAssertTrue(model.dashboards.isEmpty)
    }

    // MARK: S3

    func testAnOpenDashboardShowsTheLastViewReadOnlyAndATapSendsNothing() async throws {
        let agent = try syncedPhone(view: tree("Build is green"))
        let model = DashboardViewModel(id: "work", client: unreachable, events: NoEvents(), onUnauthorized: {})
        model.local = LocalDashboards(database: agent.database)
        await model.reload()
        XCTAssertTrue(model.showsLocal)
        XCTAssertEqual(model.view?.root, tree("Build is green"))
        XCTAssertEqual(model.view?.updated, rendered, "the line says when the Mac rendered it")

        let before = model.lastError.map { "\($0)" }
        await model.tap("go")
        XCTAssertEqual(model.notice, NeedsMac.message, "a tap says it needs the Mac")
        XCTAssertEqual(model.lastError.map { "\($0)" }, before, "a tap made no request, so nothing new failed")
        XCTAssertTrue(model.showsLocal)
    }

    func testADashboardWithNoSavedViewSaysSo() async throws {
        let agent = try syncedPhone(view: nil)
        let model = DashboardViewModel(id: "work", client: unreachable, events: NoEvents(), onUnauthorized: {})
        model.local = LocalDashboards(database: agent.database)
        await model.reload()
        XCTAssertNil(model.view?.root)
        XCTAssertEqual(model.view?.error, LocalDashboards.noView)
    }

    // MARK: S5

    func testWhenTheMacAnswersAgainTheLiveViewReplacesTheCopyAndTapsWork() async throws {
        let agent = try syncedPhone(view: tree("Old view"))
        let dashboard = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar")
        server.dashboardViews = ["work": RemoteDashboardView(dashboard: dashboard, root: tree("Live view"), updated: Date())]
        try server.start()
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let model = DashboardViewModel(id: "work", client: client, events: NoEvents(), onUnauthorized: {})
        model.local = LocalDashboards(database: agent.database)

        server.stop()
        await model.reload()
        XCTAssertTrue(model.showsLocal)
        XCTAssertEqual(model.view?.root, tree("Old view"))

        try server.start()
        await model.reload()
        XCTAssertFalse(model.showsLocal, "the screen is live again")
        XCTAssertEqual(model.view?.root, tree("Live view"))
        await model.tap("go")
        XCTAssertTrue(server.requests.contains { $0.path == "/v1/dashboards/work/click" }, "a tap goes to the Mac again")
    }
}
