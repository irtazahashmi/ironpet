import XCTest
@testable import IronPetKit

/// The text of a `textfield` or `search` goes to the Mac next to the handler id, and a plain click sends no text.
final class DashboardInputClientTests: XCTestCase {
    private var server: MockIronPetServer!
    private var client: IronPetClient!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
    }

    override func tearDown() { server.stop() }

    private func clicks() -> [[String: Any]] { server.requests.filter { $0.path == "/v1/dashboards/d-1/click" }.map(\.json) }

    func testAValueEventSendsTheTextWithTheHandler() async throws {
        _ = try await client.dashboardClick(id: "d-1", handler: "g2h1", value: "pr")
        XCTAssertEqual(clicks().last?["handler"] as? String, "g2h1")
        XCTAssertEqual(clicks().last?["value"] as? String, "pr")
    }

    func testAnEmptyTextIsStillSent() async throws {
        _ = try await client.dashboardClick(id: "d-1", handler: "g2h1", value: "")
        XCTAssertEqual(clicks().last?["value"] as? String, "")
    }

    func testAClickSendsNoValue() async throws {
        _ = try await client.dashboardClick(id: "d-1", handler: "h0")
        XCTAssertNil(clicks().last?["value"])
    }

    func testTheNodeCodesItsInputFields() throws {
        let node = DashboardNode(type: "search", value: "pr", action: "g1h0", placeholder: "Filter", submit: "g1h1")
        let decoded = try JSONDecoder().decode(DashboardNode.self, from: try JSONEncoder().encode(node))
        XCTAssertEqual(decoded, node)
        let older = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"button","label":"Go","action":"h0"}"#.utf8))
        XCTAssertNil(older.placeholder)
        XCTAssertNil(older.submit)
    }
}
