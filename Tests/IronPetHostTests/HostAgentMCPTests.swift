import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The host serves Composio's tools to its agents through ironpet's own MCP endpoint, as the Mac app does, so no agent session is given
/// the credential. Composio is a fake that answers like its MCP server and reports which key it was sent.
@MainActor
final class HostAgentMCPTests: XCTestCase {
    private static let key = "fake-composio-\(UUID().uuidString)"
    private var host: HostApp?
    private var savedServers: (() -> [JSON])?

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-mcp-\(UUID().uuidString)")
            setEnvironment("IRONPET_ROOT", root.path)
        }
        savedServers = ACPBackend.defaultMCPServers
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        if let savedServers { ACPBackend.defaultMCPServers = savedServers }
    }

    private func startHost() async throws -> HostApp {
        let key = Self.key
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "MCP host"), composioTransport: { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let sent = request.value(forHTTPHeaderField: "x-consumer-api-key") ?? ""
            var result: [String: Any] = [:]
            switch body["method"] as? String {
            case "tools/list": result = ["tools": [["name": "COMPOSIO_SEARCH_TOOLS", "inputSchema": ["type": "object"]]]]
            case "tools/call": result = ["content": [["type": "text", "text": sent == key ? "forwarded with the key" : "no key"]], "isError": false]
            default: break
            }
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
        app.composio.saveAPIKey(key)
        await app.composio.loadCredential()
        XCTAssertTrue(app.composio.isSignedIn)
        try await app.start()
        host = app
        return app
    }

    /// What `ironpet mcp` does: posts one JSON-RPC message to the port in `Paths.portFile`, with a token or without.
    private func post(_ message: [String: Any], path: String = "/mcp", token: String?) async throws -> (status: Int, json: [String: Any]) {
        let port = try XCTUnwrap(Int(try String(contentsOf: Paths.portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        if let token { request.setValue(token, forHTTPHeaderField: "x-ironpet-token") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func names(_ reply: [String: Any]) -> [String] {
        ((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /// The list every session gets is ironpet's stdio entry. The credential is in no argument, environment entry or header.
    func testTheServerListHasIronpetsEntryAndNoComposioEntryOrCredential() async throws {
        _ = try await startHost()
        let servers = ACPBackend.defaultMCPServers()
        XCTAssertEqual(servers.compactMap { $0["name"] as? String }, ["ironpet"])
        XCTAssertEqual(servers.first?["args"] as? [String], ["mcp"])
        XCTAssertNil(servers.first?["headers"])
        let json = String(decoding: try JSONSerialization.data(withJSONObject: servers), as: UTF8.self)
        XCTAssertFalse(json.contains(Self.key))
        XCTAssertFalse(json.lowercased().contains("composio"))
        let executable = try XCTUnwrap(Bundle.main.executablePath)
        let expected = MCPEndpoint.defaultServers(executable: executable, isolatedRoot: Paths.isIsolated ? Paths.root.path : nil)
        XCTAssertEqual(String(decoding: try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys), as: UTF8.self),
                       String(decoding: try JSONSerialization.data(withJSONObject: servers, options: .sortedKeys), as: UTF8.self))
    }

    /// With the local token the listener lists the three app tools beside ironpet's and still forwards a `COMPOSIO_*` call by name. Without it, or with another, it refuses.
    func testTheListenerServesComposioToolsOnlyWithTheLocalToken() async throws {
        _ = try await startHost()
        let token = try String(contentsOf: Paths.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let list = try await post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"], token: token)
        XCTAssertEqual(list.status, 200)
        XCTAssertFalse(names(list.json).contains("COMPOSIO_SEARCH_TOOLS"))
        XCTAssertTrue(AppsMCP.names.isSubset(of: Set(names(list.json))))
        XCTAssertTrue(names(list.json).contains("automations_list"), "ironpet's own tools stay")

        let call = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                   "params": ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()]], token: token)
        let text = (((call.json["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"]) as? String
        XCTAssertEqual(text, "forwarded with the key")

        for wrong in [nil, "wrong-token", String(token.dropLast())] as [String?] {
            let refused = try await post(["jsonrpc": "2.0", "id": 3, "method": "tools/list"], token: wrong)
            XCTAssertEqual(refused.status, 401, "token \(wrong == nil ? "missing" : "wrong")")
            XCTAssertTrue(refused.json.isEmpty)
        }
        let other = try await post(["jsonrpc": "2.0", "id": 4, "method": "tools/list"], path: "/v1/devices", token: token)
        XCTAssertEqual(other.status, 404, "only the MCP routes answer")
    }

    /// The token file is readable by this user only, and an older file that was more open is replaced with a new token. The port file goes away with the host.
    func testTheTokenFileIsPrivateAndThePortFileLeavesWithTheHost() async throws {
        _ = try await startHost()
        #if !os(Windows)
        func mode() throws -> Int { (try FileManager.default.attributesOfItem(atPath: Paths.tokenFile.path)[.posixPermissions] as? Int) ?? -1 }
        XCTAssertEqual(try mode(), 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: Paths.tokenFile.path)
        let again = try HostApp.loadAgentToken()
        XCTAssertEqual(try mode(), 0o600)
        XCTAssertEqual(again, try String(contentsOf: Paths.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(try HostApp.loadAgentToken(), again, "a private token is kept")
        #endif
        XCTAssertTrue(FileManager.default.fileExists(atPath: Paths.portFile.path))
        await host?.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: Paths.portFile.path))
    }

    // MARK: Port file shared with a Mac app

    private func scratchPortFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-port-\(UUID().uuidString)")
    }

    /// A port file whose port answers belongs to a running app and is left alone. One that does not answer is replaced.
    func testAPortFileWhosePortAnswersIsNotOverwritten() async throws {
        let file = scratchPortFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let app = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let alive = try XCTUnwrap(app.localAddress?.port)
        try String(alive).write(to: file, atomically: true, encoding: .utf8)
        let wroteOverLive = await HostApp.publishPort(alive + 1, in: file)
        XCTAssertFalse(wroteOverLive)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), String(alive))
        try await app.close().get()
        let wroteOverDead = await HostApp.publishPort(alive + 1, in: file)
        XCTAssertTrue(wroteOverDead)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), String(alive + 1))
    }

    /// On stop the host removes the port file only while it holds the host's own port.
    func testStopRemovesThePortFileOnlyWhileItHoldsTheHostsPort() throws {
        let file = scratchPortFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try "5000".write(to: file, atomically: true, encoding: .utf8)
        HostApp.retirePort(6000, in: file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "another process's port stays")
        HostApp.retirePort(5000, in: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
