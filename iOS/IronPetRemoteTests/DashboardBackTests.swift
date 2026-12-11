import XCTest
import IronPetKit
@testable import IronPetRemote

/// The phone's back gesture on a class dashboard that can go back.
@MainActor
final class DashboardBackTests: XCTestCase {
    var server: MockIronPetServer!
    var client: IronPetClient!
    var events: SharedEventSource!

    private let dashboard = RemoteDashboard(id: "d-1", title: "Build", icon: "hammer")

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
    }

    override func tearDown() { server.stop() }

    private func backRequests() -> Int { server.requests.filter { $0.path == "/v1/dashboards/d-1/back" }.count }

    func testBackGoesToTheMacWhileTheViewCanGoBackAndTheViewIsReadAgain() async throws {
        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: dashboard, root: DashboardNode(type: "text", text: "Detail"), canGoBack: true)]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        await model.reload()
        XCTAssertTrue(model.canGoBack)

        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: dashboard, root: DashboardNode(type: "text", text: "List"))]
        await model.back()
        XCTAssertEqual(backRequests(), 1)
        XCTAssertFalse(model.canGoBack)
        XCTAssertEqual(model.view?.root?.text, "List")
    }

    func testBackDoesNothingWhenTheViewCannotGoBack() async {
        server.dashboardViews = ["d-1": RemoteDashboardView(dashboard: dashboard, root: DashboardNode(type: "text", text: "List"))]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        await model.reload()
        XCTAssertFalse(model.canGoBack)
        await model.back()
        XCTAssertEqual(backRequests(), 0)
    }

    func testAnOlderMacsViewDecodesWithoutCanGoBack() throws {
        let old = Data(#"{"dashboard":{"id":"d","title":"T","icon":"star","color":"blue","shows_count":false,"approval":"approved","capabilities":[]}}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteDashboardView.self, from: old)
        XCTAssertNil(decoded.canGoBack)
    }
}
