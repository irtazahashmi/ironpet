import XCTest
@testable import IronPet
@testable import IronPetCore

/// The built-in inbox review must reach the read-only scope: the bridge picks `/mcp/review` from `IRONPET_MCP_SCOPE=review`, and the
/// loopback server routes that path to the review scope. A wrong path would silently give the review the full tool set.
@MainActor
final class ReviewEndpointRoutingTests: XCTestCase {
    private var server: EventServer!

    override func setUp() async throws {
        try await super.setUp()
        server = EventServer(token: "test-token") { _ in }
        server.onAgentAPI = { request, respond in MCPEndpoint.route(request, automations: { nil }, tasks: { nil }, respond: respond) }
        // A port range of its own, not the app's, and not AutomationServerTests'.
        try server.start(preferredPort: UInt16.random(in: 48_000...58_000))
    }

    private func post(_ path: String, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("test-token", forHTTPHeaderField: "x-ironpet-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func names(_ path: String) async throws -> Set<String> {
        let reply = try await post(path, "tools/list")
        let tools = try XCTUnwrap((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        return Set(tools.compactMap { $0["name"] as? String })
    }

    func testTheReviewPathServesOnlyTheReadOnlyToolsAndTheOthersServeMore() async throws {
        let review = try await names(MCPEndpoint.reviewPath)
        XCTAssertEqual(review, MCPEndpoint.reviewTools)
        let full = try await names("/mcp")
        XCTAssertTrue(full.isSuperset(of: MCPEndpoint.reviewTools))
        XCTAssertTrue(full.contains("inbox_resolve") && full.contains("memory_remember"))
        let job = try await names(MCPEndpoint.jobPath)
        XCTAssertTrue(job.contains("inbox_resolve"), "the job scope is not the review scope")
    }

    func testTheReviewPathRefusesAWriteToolEvenByName() async throws {
        for tool in ["inbox_resolve", "inbox_add", "memory_remember", "automations_create", "get"] {
            let reply = try await post(MCPEndpoint.reviewPath, "tools/call", ["name": tool, "arguments": [String: Any]()])
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true, tool)
        }
    }

    func testTheBridgePicksTheReviewPathFromTheScopeVariable() {
        XCTAssertEqual(MCPEndpoint.scopeVariable, "IRONPET_MCP_SCOPE")
        XCTAssertEqual(MCPEndpoint.path(forScope: "review"), "/mcp/review")
        XCTAssertEqual(MCPEndpoint.path(forScope: "job"), "/mcp/job")
        XCTAssertEqual(MCPEndpoint.path(forScope: nil), "/mcp")
        // The server entry the review's session gets sets that variable, on ironpet's server only.
        let servers = MCPEndpoint.reviewScoped([["name": "ironpet", "command": "/x"], ["name": "other", "command": "/y"]])
        let env = servers[0]["env"] as? [[String: Any]] ?? []
        XCTAssertEqual(env.first { $0["name"] as? String == MCPEndpoint.scopeVariable }?["value"] as? String, "review")
        XCTAssertNil(servers[1]["env"])
    }
}
