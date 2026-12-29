import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// A desktop app with Full control on another computer signs in to Composio, to a direct app and to a custom server. The app listens on
/// its own loopback address and relays the callback to the server (`RemoteRedirects`). Composio and the MCP servers are fakes.
@MainActor
final class RemoteSignInRelayTests: XCTestCase {
    private final class Log: @unchecked Sendable { // touched only under `lock`.
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    private final class HostListener: ComposioRedirectListener, @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        var count: Int { lock.withLock { started } }
        func start() async throws -> String { lock.withLock { started += 1 }; return "http://127.0.0.1:5555/callback" }
        func result() async throws -> URL { try await Task.sleep(nanoseconds: 60_000_000_000); throw CancellationError() }
    }

    private var h: RemoteServerHarness!
    private var secrets: InMemorySecretStore!
    private var file: URL!
    private var api: ConnectionsAPI!
    private var composio: ComposioAPI!
    private let hostListener = HostListener()
    private let tokenRequests = Log()
    private var local = ""
    private var far = ""
    private var farID = ""
    private var other = ""
    private var otherID = ""
    private var plain = ""
    private var phone = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private let page = "http://127.0.0.1:50123/callback"

    override func setUp() async throws {
        TestMemory.isolate()
        h = RemoteServerHarness(config: ConfigStore(memory: Config()))
        secrets = InMemorySecretStore()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("relay-connections-\(UUID().uuidString).json")
        let tokenRequests = tokenRequests
        let transport: MCPHTTPClient.Transport = { request in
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
            case "/token":
                tokenRequests.add("connection")
                return json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
            default:
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                guard let id = body["id"] else { return MCPHTTPResponse(data: Data(), status: 202) }
                var result: [String: Any] = [:]
                switch body["method"] as? String {
                case "initialize": result = ["protocolVersion": "2025-03-26", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]
                case "tools/list": result = ["tools": [["name": "search"]]]
                default: break
                }
                return json(["jsonrpc": "2.0", "id": id, "result": result])
            }
        }
        composio = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { request in
            func reply(_ object: [String: Any], _ status: Int = 200) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status) }
            switch request.url?.path ?? "" {
            case "/.well-known/oauth-protected-resource": return reply(["authorization_servers": ["https://auth.composio.dev"]])
            case "/.well-known/oauth-authorization-server":
                return reply(["authorization_endpoint": "https://auth.composio.dev/authorize", "token_endpoint": "https://auth.composio.dev/token",
                              "registration_endpoint": "https://auth.composio.dev/register"])
            case "/register": return reply(["client_id": "client-1"])
            case "/token":
                tokenRequests.add("composio")
                return reply(["access_token": "composio-access", "refresh_token": "composio-refresh", "expires_in": 3600])
            default: return reply(["error": "not found"], 404)
            }
        })
        api = ConnectionsAPI(store: ConnectionStore(file: file), secrets: ConnectionSecrets(store: secrets), transport: transport, spawner: NoSpawns(), composio: composio)
        let server = h.controller.server!
        server.secrets = secrets
        server.composio = composio
        server.connections = api
        let listener = hostListener
        server.composioRedirect = { listener }
        try await h.start()
        local = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"]).token
        let granted = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        far = granted.token
        farID = granted.deviceID
        let second = try await h.pairDevice(name: "Second PC", extra: ["device_kind": "windows"], headers: network)
        other = second.token
        otherID = second.deviceID
        let plainPaired = try await h.pairDevice(name: "Plain PC", extra: ["device_kind": "windows"], headers: network)
        plain = plainPaired.token
        phone = try await h.pairDevice(name: "Phone").token
        XCTAssertTrue(h.service.setFullControlAccess(farID, granted: true))
        XCTAssertTrue(h.service.setFullControlAccess(otherID, granted: true))
        // A desktop app that pairs with a code holds Full control from the start, so this one has it taken away.
        XCTAssertTrue(h.service.setFullControlAccess(plainPaired.deviceID, granted: false))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: file)
        await h.stop()
    }

    private final class NoSpawns: ProcessSpawner, @unchecked Sendable {
        func spawn(_ spec: ProcessSpec) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
        func shell(command: String, environment: [String: String]?) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil, network: Bool = true) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body, headers: network ? self.network : [:])
    }

    private func text(_ reply: RemoteReply) -> String { String(decoding: reply.data, as: UTF8.self) }
    private func code(_ reply: RemoteReply) -> String? { (reply.json["error"] as? [String: Any])?["code"] as? String }
    private func message(_ reply: RemoteReply) -> String { (reply.json["error"] as? [String: Any])?["message"] as? String ?? "" }

    private func query(_ url: String, _ name: String) -> String? {
        URL(string: url).flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == name }?.value
    }

    private func waitFor(_ id: String, _ state: String) async throws -> [String: Any] {
        var json: [String: Any] = [:]
        for _ in 0..<100 {
            json = try await call("GET", "/v1/connections/sign-ins/\(id)", as: far).json
            if json["state"] as? String == state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return json
    }

    private func composioState(_ state: String) async throws -> [String: Any] {
        var json: [String: Any] = [:]
        for _ in 0..<100 {
            json = try await call("GET", "/v1/composio", as: far).json
            if json["state"] as? String == state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return json
    }

    private func startDirect(as token: String? = nil) async throws -> (id: String, relay: String, state: String) {
        let started = try await call("POST", "/v1/connections/apps/notion/connect", as: token ?? far, ["redirect": page])
        XCTAssertEqual(started.status, 200, text(started))
        let url = started.json["url"] as? String ?? ""
        XCTAssertEqual(query(url, "redirect_uri"), page)
        return (started.json["sign_in"] as? String ?? "", started.json["redirect_id"] as? String ?? "", query(url, "state") ?? "")
    }

    // MARK: S1

    func testComposioSignInFromAnotherComputerIsRelayedAndTheServerSavesIt() async throws {
        let started = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        XCTAssertEqual(started.status, 200, text(started))
        let url = try XCTUnwrap(started.json["url"] as? String)
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String)
        XCTAssertEqual(URL(string: url)?.host, "auth.composio.dev")
        XCTAssertEqual(query(url, "redirect_uri"), page, "the authorize URL carries the app's own address")
        XCTAssertEqual(hostListener.count, 0, "the server's own listener is not used")
        let waiting = try await call("GET", "/v1/composio", as: far)
        XCTAssertEqual(waiting.json["state"] as? String, "signing_in")

        let state = try XCTUnwrap(query(url, "state"))
        let posted = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(page)?code=the-code&state=\(state)"])
        XCTAssertEqual(posted.status, 200, text(posted))
        XCTAssertFalse(text(posted).contains("the-code"))
        let done = try await composioState("signed_in")
        XCTAssertEqual(done["state"] as? String, "signed_in", "\(done)")
        XCTAssertEqual(ComposioCredentialStore(store: secrets).load()?.secret, "composio-access")
        let shown = try await call("GET", "/v1/composio", as: far)
        XCTAssertFalse(text(shown).contains("composio-access"))
    }

    // MARK: S2

    func testADirectAppIsRelayedAndItsSecretStaysOnTheServer() async throws {
        let started = try await startDirect()
        XCTAssertFalse(started.relay.isEmpty)
        let posted = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": "\(page)?code=the-code&state=\(started.state)"])
        XCTAssertEqual(posted.status, 200, text(posted))
        let done = try await waitFor(started.id, "done")
        XCTAssertEqual(done["state"] as? String, "done", "\(done)")
        let connection = try XCTUnwrap(done["connection_id"] as? String)
        let list = try await call("GET", "/v1/connections", as: far)
        let row = try XCTUnwrap((list.json["connections"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["id"] as? String, connection)
        XCTAssertEqual(row["has_secret"] as? Bool, true)
        XCTAssertNotNil(ConnectionSecrets(store: secrets).load(connection), "the secret is in the host's store")
        for answer in [text(list), text(posted), String(describing: done)] {
            XCTAssertFalse(answer.contains("access-1") || answer.contains("refresh-1") || answer.contains("the-code"))
        }
    }

    func testACustomServerWithABrowserSignInIsRelayed() async throws {
        let started = try await call("POST", "/v1/connections/custom", as: far, ["name": "Mine", "url": "https://mcp.example.com/mcp", "auth": "oauth", "redirect": page])
        XCTAssertEqual(started.status, 200, text(started))
        let id = try XCTUnwrap(started.json["sign_in"] as? String)
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String)
        let state = try XCTUnwrap(query(started.json["url"] as? String ?? "", "state"))
        let posted = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(page)?code=c&state=\(state)"])
        XCTAssertEqual(posted.status, 200, text(posted))
        let done = try await waitFor(id, "done")
        XCTAssertEqual(done["state"] as? String, "done", "\(done)")
        XCTAssertEqual(api.connections.first?.route, .custom)
        let connection = try XCTUnwrap(done["connection_id"] as? String)
        XCTAssertNotNil(ConnectionSecrets(store: secrets).load(connection))
    }

    // MARK: S3

    func testAnotherDeviceOrAnotherAddressCannotFinishASignIn() async throws {
        let started = try await startDirect()
        let callback = "?code=the-code&state=\(started.state)"
        let stranger = try await call("POST", "/v1/redirects/\(started.relay)", as: other, ["url": page + callback])
        XCTAssertEqual(stranger.status, 404, text(stranger))
        let unknown = try await call("POST", "/v1/redirects/nope", as: far, ["url": page + callback])
        XCTAssertEqual(unknown.status, 404)
        for wrong in ["http://127.0.0.1:50124/callback", "http://127.0.0.1:50123/other", "http://localhost:50123/callback", "https://127.0.0.1:50123/callback"] {
            let refused = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": wrong + callback])
            XCTAssertEqual(refused.status, 400, wrong)
            XCTAssertFalse(text(refused).contains("the-code"))
        }
        let missing = try await call("POST", "/v1/redirects/\(started.relay)", as: far, [:])
        XCTAssertEqual(missing.status, 400)
        XCTAssertTrue(api.connections.isEmpty)
        let waiting = try await call("GET", "/v1/connections/sign-ins/\(started.id)", as: far)
        XCTAssertEqual(waiting.json["state"] as? String, "waiting", "the refused posts did not end the sign-in")

        let right = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": page + callback])
        XCTAssertEqual(right.status, 200)
        let again = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": page + callback])
        XCTAssertEqual(again.status, 409)
        let finished = try await waitFor(started.id, "done")
        XCTAssertEqual(finished["state"] as? String, "done")
    }

    func testACallbackWithAnotherStateSavesNothing() async throws {
        let started = try await startDirect()
        let posted = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": "\(page)?code=the-code&state=another"])
        XCTAssertEqual(posted.status, 200)
        let failed = try await waitFor(started.id, "failed")
        XCTAssertEqual(failed["state"] as? String, "failed", "\(failed)")
        XCTAssertTrue(api.connections.isEmpty)
        XCTAssertTrue(tokenRequests.all.isEmpty, "no code was exchanged")

        let composioStart = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        let relay = try XCTUnwrap(composioStart.json["redirect_id"] as? String)
        _ = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(page)?code=the-code&state=another"])
        let signedOut = try await composioState("signed_out")
        XCTAssertEqual(signedOut["state"] as? String, "signed_out")
        XCTAssertNil(ComposioCredentialStore(store: secrets).load())
        XCTAssertTrue(tokenRequests.all.isEmpty)
    }

    // MARK: S4

    func testAnUnfinishedSignInExpiresWithTheReason() async throws {
        h.controller.server!.redirects = RemoteRedirects(timeout: 0.3)
        let started = try await startDirect()
        let failed = try await waitFor(started.id, "failed")
        XCTAssertEqual(failed["error"] as? String, "The sign-in was not finished in time.")
        let late = try await call("POST", "/v1/redirects/\(started.relay)", as: far, ["url": "\(page)?code=c&state=\(started.state)"])
        XCTAssertEqual(late.status, 409)

        _ = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        let out = try await composioState("signed_out")
        XCTAssertEqual(out["error"] as? String, "The sign-in was not finished in time.", "\(out)")
        let again = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        XCTAssertEqual(again.status, 200, "the button works again")
    }

    func testCancellingASignInEndsItAndAStartAnswersANewPage() async throws {
        let first = try await startDirect()
        let cancelled = try await call("DELETE", "/v1/connections/sign-ins/\(first.id)", as: far)
        XCTAssertEqual(cancelled.json["state"] as? String, "failed")
        XCTAssertNotNil(cancelled.json["error"] as? String)
        let afterCancel = try await call("POST", "/v1/redirects/\(first.relay)", as: far, ["url": "\(page)?code=c&state=\(first.state)"])
        XCTAssertEqual(afterCancel.status, 409)
        let second = try await startDirect()
        XCTAssertNotEqual(second.id, first.id)

        let composioFirst = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        let firstURL = try XCTUnwrap(composioFirst.json["url"] as? String)
        let busy = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        XCTAssertEqual(busy.status, 409)
        let cancelledComposio = try await call("DELETE", "/v1/composio/sign-in", as: far)
        XCTAssertEqual(cancelledComposio.status, 200, text(cancelledComposio))
        XCTAssertEqual(cancelledComposio.json["state"] as? String, "signed_out")
        XCTAssertEqual(cancelledComposio.json["error"] as? String, "The sign-in was cancelled.")
        let next = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": page])
        XCTAssertEqual(next.status, 200, text(next))
        XCTAssertNotEqual(next.json["url"] as? String, firstURL)
        let idle = try await call("DELETE", "/v1/composio/sign-in", as: other)
        XCTAssertEqual(idle.status, 200, "cancelling when nothing waits is harmless")
    }

    // MARK: S5

    func testWithoutFullControlTheStartRoutesAndTheCallbackAreRefusedWithAMessage() async throws {
        for (method, path, body) in [("POST", "/v1/composio/sign-in", ["redirect": page]), ("POST", "/v1/connections/apps/notion/connect", ["redirect": page]),
                                     ("POST", "/v1/connections/custom", ["name": "x", "url": "https://mcp.example.com/mcp", "auth": "oauth", "redirect": page]),
                                     ("POST", "/v1/redirects/x", ["url": page]), ("DELETE", "/v1/composio/sign-in", [:])] as [(String, String, [String: Any])] {
            let reply = try await call(method, path, as: plain, body)
            XCTAssertEqual(reply.status, 403, path)
            XCTAssertEqual(code(reply), "desktop_only", path)
            XCTAssertTrue(message(reply).contains("Plain PC"), message(reply))
            XCTAssertTrue(message(reply).contains("Settings → Devices"), message(reply))
            let refused = try await call(method, path, as: phone, body, network: false)
            XCTAssertEqual(refused.status, 403, "a phone never passes: \(path)")
        }
        XCTAssertTrue(api.connections.isEmpty)
        let account = try await call("GET", "/v1/composio", as: far)
        XCTAssertEqual(account.json["state"] as? String, "signed_out")
    }

    func testAnAppThatSendsNoRedirectOrABadOneIsRefused() async throws {
        let none = try await call("POST", "/v1/composio/sign-in", as: far, [:])
        XCTAssertEqual(none.status, 403)
        XCTAssertEqual(code(none), "server_computer_only")
        let older = try await call("POST", "/v1/connections/apps/notion/connect", as: far, [:])
        XCTAssertEqual(code(older), "server_computer_only")
        for bad in ["http://127.0.0.1:80/callback", "http://127.0.0.1:50123/callback?x=1", "http://127.0.0.1:50123/callback#f", "http://example.com:50123/callback",
                    "http://127.0.0.1:50123/", "https://127.0.0.1:50123/callback", "http://user@127.0.0.1:50123/callback", "http://127.0.0.1:70000/callback"] {
            let reply = try await call("POST", "/v1/composio/sign-in", as: far, ["redirect": bad])
            XCTAssertEqual(reply.status, 400, bad)
        }
        let account = try await call("GET", "/v1/composio", as: far)
        XCTAssertEqual(account.json["state"] as? String, "signed_out")
    }

    // MARK: S6

    func testTheDesktopOnTheServersComputerKeepsTheHostsListenerAndGetsNoRelay() async throws {
        let started = try await call("POST", "/v1/connections/apps/notion/connect", as: local, ["redirect": page], network: false)
        XCTAssertEqual(started.status, 200, text(started))
        XCTAssertNil(started.json["redirect_id"])
        XCTAssertEqual(query(started.json["url"] as? String ?? "", "redirect_uri"), "http://127.0.0.1:5555/callback")
        let composioStart = try await call("POST", "/v1/composio/sign-in", as: local, ["redirect": page], network: false)
        XCTAssertEqual(composioStart.status, 200, text(composioStart))
        XCTAssertNil(composioStart.json["redirect_id"])
        XCTAssertEqual(query(composioStart.json["url"] as? String ?? "", "redirect_uri"), "http://127.0.0.1:5555/callback")
        XCTAssertEqual(hostListener.count, 2)
        _ = try await call("DELETE", "/v1/composio/sign-in", as: local, network: false)
    }
}
