import XCTest
import IronPetKit
@testable import IronPetRemote

/// Typing in a dashboard's field on the phone reaches the Mac with the handler id and the text.
@MainActor
final class DashboardInputTests: XCTestCase {
    var server: MockIronPetServer!
    var client: IronPetClient!
    var events: SharedEventSource!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
    }

    override func tearDown() { server.stop() }

    private func clicks() -> [[String: Any]] { server.requests.filter { $0.path == "/v1/dashboards/d-1/click" }.map(\.json) }

    func testATypedTextAndASubmitReachTheMacWithTheirHandlers() async {
        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: RemoteDashboard(id: "d-1", title: "Search", icon: "magnifyingglass"), root: DashboardNode(type: "text", text: "x"))]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        await model.tap("g1h0", value: "pr")
        await model.tap("g1h1", value: "pr")
        XCTAssertEqual(clicks().map { $0["handler"] as? String }, ["g1h0", "g1h1"])
        XCTAssertEqual(clicks().map { $0["value"] as? String }, ["pr", "pr"])
    }

    func testAQueuedChangeAndSubmitGoOutInOrder() async {
        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: RemoteDashboard(id: "d-1", title: "Search", icon: "magnifyingglass"), root: DashboardNode(type: "text", text: "x"))]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        for event in [DashboardValueEvent(action: "g1h0", value: "p"), DashboardValueEvent(action: "g1h0", value: "pr"), DashboardValueEvent(action: "g1h1", value: "pr", isSubmit: true)] {
            model.values.enqueue(event) { await model.tap($0.action, value: $0.value) }
        }
        let deadline = Date().addingTimeInterval(10)
        while clicks().count < 2, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(clicks().map { $0["handler"] as? String }, ["g1h0", "g1h1"], "the two changes collapsed and the submit stayed last")
        XCTAssertEqual(clicks().map { $0["value"] as? String }, ["pr", "pr"])
    }

    func testASecureSubmitReachesTheMacAsSecretWithNoValue() async {
        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: RemoteDashboard(id: "d-1", title: "Vault", icon: "lock"), root: DashboardNode(type: "text", text: "x"))]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        let text = "p ä$\"x' 🙂 "
        model.values.enqueue(DashboardValueEvent(action: "g1h0", value: text, isSubmit: true, isSecret: true)) { await model.tap($0) }
        let deadline = Date().addingTimeInterval(10)
        while clicks().isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(clicks().count, 1)
        XCTAssertEqual(clicks().first?["handler"] as? String, "g1h0")
        XCTAssertEqual(clicks().first?["secret"] as? String, text)
        XCTAssertNil(clicks().first?["value"], "the body has no value key")
        XCTAssertFalse(clicks().first?.keys.contains("value") ?? true)
    }
}
