import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// The routes behind the Windows and Linux Connect apps page: direct apps, custom servers and the browser sign-ins the host finishes.
/// The MCP servers and Composio are fakes, so nothing needs an account.
@MainActor
final class RemoteConnectionsRouteTests: XCTestCase {
    private final class Log: @unchecked Sendable { // touched only under `lock`.
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    private final class Spawns: ProcessSpawner, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var spawned: Int { lock.withLock { count } }
        func spawn(_ spec: ProcessSpec) throws -> RunningProcess { lock.withLock { count += 1 }; throw CocoaError(.fileNoSuchFile) }
        func shell(command: String, environment: [String: String]?) throws -> RunningProcess { lock.withLock { count += 1 }; throw CocoaError(.fileNoSuchFile) }
    }

    private final class StubRedirect: ComposioRedirectListener, @unchecked Sendable { // `back`, `waiting` and `stopped` are touched only under `lock`.
        private let lock = NSLock()
        private var back: URL?
        private var stopped = false
        private var waiting: CheckedContinuation<URL, Error>?
        func start() async throws -> String { "http://127.0.0.1:5555/callback" }
        func result() async throws -> URL {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let back { lock.unlock(); continuation.resume(returning: back) }
                else if stopped { lock.unlock(); continuation.resume(throwing: CancellationError()) }
                else { waiting = continuation; lock.unlock() }
            }
        }
        func send(_ url: URL) {
            lock.lock(); back = url; let continuation = waiting; waiting = nil; lock.unlock()
            continuation?.resume(returning: url)
        }
        func cancel() {
            lock.lock(); stopped = true; let continuation = waiting; waiting = nil; lock.unlock()
            continuation?.resume(throwing: CancellationError())
        }
    }

    private var h: RemoteServerHarness!
    private var secrets: InMemorySecretStore!
    private var file: URL!
    private var api: ConnectionsAPI!
    private var redirect = StubRedirect()
    private let composioLog = Log()
    private let serverLog = Log()
    private let spawner = Spawns()
    private var desktop = ""
    private var phone = ""

    override func setUp() async throws {
        TestMemory.isolate()
        h = RemoteServerHarness(config: ConfigStore(memory: Config()))
        secrets = InMemorySecretStore()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("connections-\(UUID().uuidString).json")
        let serverLog = serverLog
        let transport: MCPHTTPClient.Transport = { request in
            serverLog.add(request.url?.host ?? "")
            func json(_ object: [String: Any], _ status: Int = 200) -> MCPHTTPResponse {
                MCPHTTPResponse(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status: status)
            }
            switch request.url?.path ?? "" {
            case "/.well-known/oauth-protected-resource/mcp": return json(["authorization_servers": ["https://auth.example.com"]])
            case "/.well-known/oauth-authorization-server":
                return request.url?.host == "auth.example.com"
                    ? json(["authorization_endpoint": "https://auth.example.com/authorize", "token_endpoint": "https://auth.example.com/token",
                            "registration_endpoint": "https://auth.example.com/register"])
                    : json([:], 404)
            case "/register": return json(["client_id": "client-1"], 201)
            case "/token": return json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
            default:
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                guard let id = body["id"] else { return MCPHTTPResponse(data: Data(), status: 202) }
                var result: [String: Any] = [:]
                switch body["method"] as? String {
                case "initialize": result = ["protocolVersion": "2025-03-26", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]
                case "tools/list": result = ["tools": [["name": "search", "description": "Search"], ["name": "read"]]]
                default: break
                }
                return json(["jsonrpc": "2.0", "id": id, "result": result])
            }
        }
        let composioLog = composioLog
        let composio = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { request in
            composioLog.add(request.url?.host ?? "")
            return (Data("{}".utf8), 200)
        })
        api = ConnectionsAPI(store: ConnectionStore(file: file), secrets: ConnectionSecrets(store: secrets), transport: transport, spawner: spawner, composio: composio)
        h.controller.server!.secrets = secrets
        h.controller.server!.composio = composio
        h.controller.server!.connections = api
        let stub = redirect
        h.controller.server!.composioRedirect = { stub }
        try await h.start()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: file)
        await h.stop()
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    private func text(_ reply: RemoteReply) -> String { String(decoding: reply.data, as: UTF8.self) }

    private func waitFor(_ id: String, _ state: String) async throws -> [String: Any] {
        var json: [String: Any] = [:]
        for _ in 0..<100 {
            json = try await call("GET", "/v1/connections/sign-ins/\(id)", as: desktop).json
            if json["state"] as? String == state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return json
    }

    // MARK: S1

    func testEveryConnectionsRouteRefusesOtherDevicesReadsIncluded() async throws {
        for (method, path) in [("GET", "/v1/connections"), ("POST", "/v1/connections/apps/notion/connect"), ("GET", "/v1/connections/sign-ins/x"),
                               ("DELETE", "/v1/connections/sign-ins/x"), ("POST", "/v1/connections/custom/test"), ("POST", "/v1/connections/custom"),
                               ("PUT", "/v1/connections/custom/x"), ("PATCH", "/v1/connections/x"), ("DELETE", "/v1/connections/x")] {
            let reply = try await call(method, path, as: phone, ["GET", "DELETE"].contains(method) ? nil : ["name": "x", "enabled": true])
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        }
        XCTAssertTrue(api.connections.isEmpty)
        XCTAssertTrue(serverLog.all.isEmpty)
    }

    func testCatalogueEntriesNameTheirRouteAndServer() async throws {
        let search = try await call("GET", "/v1/composio/search?q=notion", as: desktop)
        let notion = try XCTUnwrap((search.json["apps"] as? [[String: Any]])?.first { $0["slug"] as? String == "notion" })
        XCTAssertEqual(notion["route"] as? String, "direct")
        XCTAssertEqual(notion["url"] as? String, "https://mcp.notion.com/mcp")
        let gmailSearch = try await call("GET", "/v1/composio/search?q=gmail", as: desktop)
        let gmail = try XCTUnwrap((gmailSearch.json["apps"] as? [[String: Any]])?.first { $0["slug"] as? String == "gmail" })
        XCTAssertEqual(gmail["route"] as? String, "composio")
        XCTAssertTrue(gmail["url"] is NSNull)
    }

    // MARK: S2: a direct app never touches Composio

    func testDirectConnectFinishesOnTheRedirectAndSendsNothingToComposio() async throws {
        let started = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:])
        XCTAssertEqual(started.status, 200, text(started))
        let id = try XCTUnwrap(started.json["sign_in"] as? String)
        let page = try XCTUnwrap(URL(string: started.json["url"] as? String ?? ""))
        XCTAssertEqual(page.host, "auth.example.com")
        let state = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
        let v1 = try await call("GET", "/v1/connections/sign-ins/\(id)", as: desktop).json["state"] as? String
        XCTAssertEqual(v1, "waiting")

        redirect.send(try XCTUnwrap(URL(string: "http://127.0.0.1:5555/callback?code=the-code&state=\(state)")))
        let done = try await waitFor(id, "done")
        XCTAssertEqual(done["state"] as? String, "done")
        let connectionID = try XCTUnwrap(done["connection_id"] as? String)

        let list = try await call("GET", "/v1/connections", as: desktop)
        let rows = try XCTUnwrap(list.json["connections"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["id"] as? String, connectionID)
        XCTAssertEqual(rows.first?["route"] as? String, "direct")
        XCTAssertEqual(rows.first?["app"] as? String, "notion")
        XCTAssertFalse(text(list).contains("access-1"))
        XCTAssertFalse(text(list).contains("refresh-1"))

        let again = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:])
        XCTAssertEqual(again.json["connected"] as? Bool, true)
        XCTAssertTrue(composioLog.all.isEmpty, "a direct app never contacts Composio")
        XCTAssertFalse(serverLog.all.contains { $0.contains("composio") })
    }

    func testConnectRefusesAnUnknownOrComposioOnlyAppAndANewPressReplacesTheWaitingOne() async throws {
        let v2 = try await call("POST", "/v1/connections/apps/gmail/connect", as: desktop, [:]).status
        XCTAssertEqual(v2, 400)
        let v3 = try await call("POST", "/v1/connections/apps/nope/connect", as: desktop, [:]).status
        XCTAssertEqual(v3, 400)
        let v4 = try await call("POST", "/v1/connections/apps/..%2Fetc/connect", as: desktop, [:]).status
        XCTAssertEqual(v4, 400)
        let first = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:])
        let second = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:])
        let firstID = try XCTUnwrap(first.json["sign_in"] as? String)
        XCTAssertNotEqual(firstID, second.json["sign_in"] as? String)
        let v5 = try await call("GET", "/v1/connections/sign-ins/\(firstID)", as: desktop).json["state"] as? String
        XCTAssertEqual(v5, "failed")
    }

    func testCancelStopsAWaitingSignInAndAnUnknownOneIsNotFound() async throws {
        let started = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:])
        let id = try XCTUnwrap(started.json["sign_in"] as? String)
        let cancelled = try await call("DELETE", "/v1/connections/sign-ins/\(id)", as: desktop)
        XCTAssertEqual(cancelled.json["state"] as? String, "failed")
        XCTAssertEqual(cancelled.json["error"] as? String, "cancelled")
        try await Task.sleep(nanoseconds: 200_000_000)
        let v6 = try await call("GET", "/v1/connections/sign-ins/\(id)", as: desktop).json["error"] as? String
        XCTAssertEqual(v6, "cancelled")
        XCTAssertTrue(api.connections.isEmpty)
        let v7 = try await call("GET", "/v1/connections/sign-ins/nope", as: desktop).status
        XCTAssertEqual(v7, 404)
        let v8 = try await call("DELETE", "/v1/connections/sign-ins/nope", as: desktop).status
        XCTAssertEqual(v8, 404)
    }

    func testAHostWithNoRedirectListenerCannotSignIn() async throws {
        h.controller.server!.composioRedirect = nil
        let v9 = try await call("POST", "/v1/connections/apps/notion/connect", as: desktop, [:]).status
        XCTAssertEqual(v9, 503)
    }

    // MARK: S4

    func testACustomServerTokenGoesToTheSecretStoreAndNeverToTheFileOrAnAnswer() async throws {
        let body: [String: Any] = ["name": "Docs", "url": "https://example.com/mcp", "auth": "token", "token": "tok_super_secret"]
        let added = try await call("POST", "/v1/connections/custom", as: desktop, body)
        XCTAssertEqual(added.status, 200, text(added))
        let connection = try XCTUnwrap(added.json["connection"] as? [String: Any])
        XCTAssertEqual(connection["route"] as? String, "custom")
        XCTAssertEqual(connection["has_secret"] as? Bool, true)
        XCTAssertFalse(text(added).contains("tok_super_secret"))
        let id = try XCTUnwrap(connection["id"] as? String)
        let onDisk = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(onDisk.contains("tok_super_secret"), "connections.json holds no secret")
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(id)?.value, "tok_super_secret", "the secret is in the secret store")
        let checked = try await call("GET", "/v1/connections?check=1", as: desktop)
        XCTAssertFalse(text(checked).contains("tok_super_secret"))

        let edited = try await call("PUT", "/v1/connections/custom/\(id)", as: desktop,
                                    ["name": "Docs 2", "url": "https://example.com/mcp", "auth": "token", "token": ""])
        XCTAssertEqual(edited.status, 200, text(edited))
        XCTAssertEqual((edited.json["connection"] as? [String: Any])?["name"] as? String, "Docs 2")
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(id)?.value, "tok_super_secret", "a blank token keeps the stored one")
        let replaced = try await call("PUT", "/v1/connections/custom/\(id)", as: desktop,
                                      ["name": "Docs 2", "url": "https://example.com/mcp", "auth": "token", "token": "new_token"])
        XCTAssertEqual(replaced.status, 200)
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(id)?.value, "new_token")
    }

    func testAStoredSecretIsNotSentToAnotherAddress() async throws {
        let added = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "Docs", "url": "https://example.com/mcp", "auth": "token", "token": "tok_a"])
        let id = try XCTUnwrap((added.json["connection"] as? [String: Any])?["id"] as? String)
        let moved: [String: Any] = ["id": id, "name": "Docs", "url": "https://other.example.org/mcp", "auth": "token", "token": ""]
        let v17 = try await call("PUT", "/v1/connections/custom/\(id)", as: desktop, moved).status
        XCTAssertEqual(v17, 400, "a new address needs its own token")
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(id)?.value, "tok_a")
        let v18 = try await call("POST", "/v1/connections/custom/test", as: desktop, moved).status
        XCTAssertEqual(v18, 400)
    }

    func testAnEnvironmentNameMustBeAVariableName() async throws {
        for name in ["A=B", "1A", "has space", ""] {
            let v19 = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "x", "command": "a", "environment": [name: "v"]]).status
            XCTAssertEqual(v19, 400, name)
        }
    }

    func testTestShowsToolsOrTheErrorAndFillsASecretFromTheStoredOne() async throws {
        let tools = try await call("POST", "/v1/connections/custom/test", as: desktop, ["name": "Docs", "url": "https://example.com/mcp", "auth": "none"])
        XCTAssertEqual(tools.status, 200, text(tools))
        XCTAssertEqual((tools.json["tools"] as? [[String: Any]])?.map { $0["name"] as? String }, ["search", "read"])
        let added = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "Docs", "url": "https://example.com/mcp", "auth": "token", "token": "t"])
        let id = try XCTUnwrap((added.json["connection"] as? [String: Any])?["id"] as? String)
        let again = try await call("POST", "/v1/connections/custom/test", as: desktop,
                                   ["id": id, "name": "Docs", "url": "https://example.com/mcp", "auth": "token", "token": ""])
        XCTAssertEqual(again.status, 200, text(again))
    }

    func testACommandNeedsConfirmationBeforeItRuns() async throws {
        let body: [String: Any] = ["name": "Local", "command": "node", "arguments": ["server.js"], "environment": ["API_KEY": "env_secret"]]
        let refused = try await call("POST", "/v1/connections/custom/test", as: desktop, body)
        XCTAssertEqual(refused.status, 400)
        XCTAssertEqual(spawner.spawned, 0, "nothing ran before the user agreed")
        var confirmed = body
        confirmed["confirmed"] = true
        let failed = try await call("POST", "/v1/connections/custom/test", as: desktop, confirmed)
        XCTAssertEqual(failed.status, 502)
        XCTAssertEqual((failed.json["error"] as? [String: Any])?["code"] as? String, "connection")
        XCTAssertGreaterThan(spawner.spawned, 0)

        let added = try await call("POST", "/v1/connections/custom", as: desktop, body)
        XCTAssertEqual(added.status, 200, text(added))
        XCTAssertEqual(spawner.spawned, 1, "saving a command starts nothing")
        let connection = try XCTUnwrap(added.json["connection"] as? [String: Any])
        XCTAssertEqual(connection["environment_names"] as? [String], ["API_KEY"])
        XCTAssertFalse(text(added).contains("env_secret"))
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("env_secret"))
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(try XCTUnwrap(connection["id"] as? String))?.environment["API_KEY"], "env_secret")
    }

    func testBadInputIsRefused() async throws {
        for body in [["name": "", "url": "https://example.com/mcp", "auth": "none"], ["name": "x", "url": "http://example.com/mcp", "auth": "none"],
                     ["name": "x", "url": "https://example.com/mcp", "auth": "token"], ["name": "x", "url": "https://example.com", "auth": "bogus"],
                     ["name": "x", "command": "  "], ["name": "x", "url": "https://example.com/mcp", "auth": "header", "header_name": "bad name", "header_value": "v"]] as [[String: Any]] {
            let v10 = try await call("POST", "/v1/connections/custom", as: desktop, body).status
            XCTAssertEqual(v10, 400, "\(body)")
        }
        let v11 = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "x", "arguments": "no", "command": "a"]).status
        XCTAssertEqual(v11, 400)
        let v12 = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "x", "environment": ["A": 1], "command": "a"]).status
        XCTAssertEqual(v12, 400)
        let v13 = try await call("PATCH", "/v1/connections/nope", as: desktop, ["enabled": true]).status
        XCTAssertEqual(v13, 404)
        let v14 = try await call("PUT", "/v1/connections/custom/nope", as: desktop, ["name": "x", "command": "a"]).status
        XCTAssertEqual(v14, 404)
        let v15 = try await call("DELETE", "/v1/connections/nope", as: desktop).status
        XCTAssertEqual(v15, 404)
        XCTAssertTrue(api.connections.isEmpty)
    }

    func testTurnOffAndRemove() async throws {
        let added = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "Docs", "url": "https://example.com/mcp", "auth": "none"])
        let id = try XCTUnwrap((added.json["connection"] as? [String: Any])?["id"] as? String)
        let off = try await call("PATCH", "/v1/connections/\(id)", as: desktop, ["enabled": false])
        XCTAssertEqual((off.json["connections"] as? [[String: Any]])?.first?["enabled"] as? Bool, false)
        let v16 = try await call("PATCH", "/v1/connections/\(id)", as: desktop, ["enabled": "no"]).status
        XCTAssertEqual(v16, 400)
        let removed = try await call("DELETE", "/v1/connections/\(id)", as: desktop)
        XCTAssertEqual((removed.json["connections"] as? [[String: Any]])?.count, 0)
        XCTAssertNil(ConnectionSecrets(store: secrets).load(id))
    }

    func testACustomServerWithABrowserSignInIsFinishedByTheHost() async throws {
        let started = try await call("POST", "/v1/connections/custom", as: desktop, ["name": "Mine", "url": "https://mcp.example.com/mcp", "auth": "oauth"])
        XCTAssertEqual(started.status, 200, text(started))
        let id = try XCTUnwrap(started.json["sign_in"] as? String)
        let page = try XCTUnwrap(URL(string: started.json["url"] as? String ?? ""))
        let state = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
        redirect.send(try XCTUnwrap(URL(string: "http://127.0.0.1:5555/callback?code=c&state=\(state)")))
        let done = try await waitFor(id, "done")
        XCTAssertEqual(done["state"] as? String, "done", "\(done)")
        XCTAssertEqual(api.connections.first?.route, .custom)
    }
}
