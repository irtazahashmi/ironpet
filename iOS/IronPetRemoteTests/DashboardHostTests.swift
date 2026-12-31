import IronPetKit
import XCTest
@testable import IronPetRemote

/// #936: a dashboard runs on one Mac, its host. The phone talks to that Mac directly, whichever Mac it chats with, and shows the saved
/// view read-only with "Runs on <name>, not reachable" when the host does not answer.
@MainActor
final class DashboardHostTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!
    private var hostServer: MockIronPetServer!
    private var otherServer: MockIronPetServer!

    private let hostNode = "node_00000000000000aa"
    private let otherNode = "node_00000000000000bb"
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        let name = "dashboard-host-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        hostServer = MockIronPetServer()
        otherServer = MockIronPetServer()
    }

    override func tearDownWithError() throws {
        hostServer.stop()
        otherServer.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func change(_ node: String, _ id: String, _ field: String, _ value: String) -> Change {
        sequence += 1
        return Change(id: Change.id(node: node, sequence: sequence), recordType: "dashboard", recordID: id, field: field, op: .set, value: value,
                      version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: node), nodeID: node, agentID: "\(node)/agent_default")
    }

    private func tree(_ text: String) -> DashboardNode {
        DashboardNode(type: "column", children: [DashboardNode(type: "text", text: text), DashboardNode(type: "button", label: "Go", action: "go")])
    }

    /// A phone that synced one dashboard hosted on `hostNode`, with the view that Mac last logged and the name that Mac gave itself.
    private func syncedPhone() throws -> StandaloneAgentModel {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let view = String(data: try JSONEncoder().encode(tree("Build is green")), encoding: .utf8) ?? ""
        try agent.database.apply([
            change(hostNode, "work", "title", #""Work""#), change(hostNode, "work", "icon", #""chart.bar""#), change(hostNode, "work", "color", #""green""#),
            change(hostNode, "work", "count", "false"), change(hostNode, "work", "host", "\"\(hostNode)\""),
            change(hostNode, "work", "view", String(data: try JSONEncoder().encode(view), encoding: .utf8) ?? "null"),
            change(hostNode, "work", "viewed_at", "\"2026-12-01T10:00:00Z\""),
        ])
        return agent
    }

    private func pairing(_ server: MockIronPetServer, node: String, name: String) -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token, deviceID: "dev-\(node)", nodeID: node, name: name)
    }

    /// A server that moved to a new computer keeps its node id, so the phone holds two pairings with it (#1389).
    func testTwoPairingsWithTheSameNodePickTheCurrentOneElseTheLast() {
        let old = pairing(MockIronPetServer(), node: "node-host", name: "Old Mac")
        var current = pairing(MockIronPetServer(), node: "node-host", name: "New Mac")
        current = PairedDevice(endpoint: current.endpoint, token: current.token, deviceID: "dev-current", nodeID: "node-host", name: "New Mac")
        let other = pairing(MockIronPetServer(), node: "node-other", name: "Other")
        let route = { (current: String?, list: [PairedDevice]) in DashboardHostRoute.resolve(host: "node-host", hostName: nil, pairings: list, current: current) }
        // The current pairing wins whatever its place.
        XCTAssertEqual(route("dev-current", [current, old, other]), .direct(current))
        XCTAssertEqual(route(old.deviceID, [old, current]), .direct(old))
        // Without a current pairing among them, the last one.
        XCTAssertEqual(route("dev-node-other", [old, current, other]), .direct(current))
        XCTAssertEqual(route(nil, [old, current]), .direct(current))
        // One matching pairing: nothing changes.
        XCTAssertEqual(route("dev-current", [other, old]), .direct(old))
    }

    // MARK: S5

    func testThePhoneTalksToTheHostNotToTheMacItChatsWith() async throws {
        try hostServer.start()
        try otherServer.start()
        let dashboard = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", host: hostNode, hostName: "Mac A")
        hostServer.dashboardViews = ["work": RemoteDashboardView(dashboard: dashboard, root: tree("Live from A"), updated: Date())]
        let chatsWith = pairing(otherServer, node: otherNode, name: "Mac B")
        let host = pairing(hostServer, node: hostNode, name: "Mac A")

        // The Mac the phone chats with comes first, as it does in the phone's list.
        let route = DashboardHostRoute.resolve(host: hostNode, hostName: "Mac A", pairings: [chatsWith, host])
        XCTAssertEqual(route, .direct(host))
        XCTAssertEqual(route.hostName, "Mac A")

        let client = try XCTUnwrap(route.client)
        let model = DashboardViewModel(id: "work", client: client, events: NoEvents(), onUnauthorized: {})
        model.hostName = route.hostName
        model.local = LocalDashboards(database: try syncedPhone().database)
        await model.reload()
        XCTAssertEqual(model.view?.root, tree("Live from A"))
        XCTAssertFalse(model.showsLocal)
        XCTAssertNil(model.hostNotice)

        await model.tap("go")
        XCTAssertEqual(hostServer.requests.filter { $0.path == "/v1/dashboards/work/click" }.count, 1, "the tap reached the host")
        XCTAssertTrue(otherServer.requests.isEmpty, "the Mac the phone chats with was not asked: no relaying")
    }

    func testAHostTheMacIsNotPairedWithHasNoRoute() {
        let chatsWith = pairing(otherServer, node: otherNode, name: "Mac B")
        let route = DashboardHostRoute.resolve(host: hostNode, hostName: "Mac A", pairings: [chatsWith])
        XCTAssertEqual(route, .notPaired(hostName: "Mac A"))
        XCTAssertNil(route.client)
        XCTAssertEqual(DashboardHostRoute.resolve(host: nil, hostName: nil, pairings: [chatsWith]), .unknown)
    }

    func testAnApproveGoesToTheHostThatWillSaveIt() async throws {
        try hostServer.start()
        try otherServer.start()
        let pending = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", approval: "pending", pendingTokens: ["run:gh"], host: hostNode, hostName: "Mac A")
        let list = DashboardsModel(client: IronPetClient(endpoint: ServerEndpoint(baseURL: otherServer.baseURL), token: otherServer.token),
                                   events: NoEvents(), onUnauthorized: {})
        let route = DashboardHostRoute.resolve(host: hostNode, hostName: "Mac A", pairings: [pairing(hostServer, node: hostNode, name: "Mac A")])
        list.hostClient = { _ in route.client }
        await list.approve(pending)
        XCTAssertEqual(hostServer.requests.filter { $0.path == "/v1/dashboards/work/approve" }.count, 1)
        XCTAssertTrue(otherServer.requests.filter { $0.path.contains("approve") }.isEmpty)
    }

    // MARK: S4

    func testAHostThatDoesNotAnswerShowsTheSavedViewReadOnlyAndATapDoesNothing() async throws {
        let agent = try syncedPhone()
        let local = LocalDashboards(database: agent.database)
        let saved = try XCTUnwrap(try local.list().first)
        XCTAssertEqual(saved.host, hostNode)

        // Nothing listens on port 9, as when the host is off.
        let down = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x")
        let model = DashboardViewModel(id: "work", client: down, events: NoEvents(), onUnauthorized: {})
        model.local = local
        model.hostName = "Mac A"
        await model.reload()
        XCTAssertTrue(model.showsLocal)
        XCTAssertEqual(model.view?.root, tree("Build is green"))
        XCTAssertEqual(model.hostNotice, "Runs on Mac A, not reachable")

        let before = model.lastError.map { "\($0)" }
        await model.tap("go")
        XCTAssertNil(model.notice, "a tap on the saved view does nothing")
        XCTAssertEqual(model.lastError.map { "\($0)" }, before, "no request was made, so none was queued")
    }

    func testAMacThatDoesNotRunItAnswersWithTheSavedViewAndANotice() async throws {
        try hostServer.start()
        let dashboard = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", host: hostNode, hostName: "Mac A")
        hostServer.dashboardViews = ["work": RemoteDashboardView(dashboard: dashboard, root: tree("Saved"), notice: "Runs on Mac A, not reachable")]
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: hostServer.baseURL), token: hostServer.token)
        let model = DashboardViewModel(id: "work", client: client, events: NoEvents(), onUnauthorized: {})
        await model.reload()
        XCTAssertEqual(model.hostNotice, "Runs on Mac A, not reachable")
        await model.tap("go")
        XCTAssertTrue(hostServer.requests.filter { $0.path.hasSuffix("/click") }.isEmpty)
    }

    func testAnOlderMacsDashboardDecodesWithoutAHost() throws {
        let old = Data(#"{"id":"d","title":"T","icon":"star","color":"blue","shows_count":false,"approval":"approved","capabilities":[]}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteDashboard.self, from: old)
        XCTAssertNil(decoded.host)
        XCTAssertNil(decoded.hostName)
    }
}
