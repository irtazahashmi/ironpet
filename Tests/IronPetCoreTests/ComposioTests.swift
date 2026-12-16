@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// What the Composio brief's scenarios S1, S3, S4, S5, S6 and S7 check without a Composio account. The network is a stub.
@MainActor
final class ComposioTests: XCTestCase {
    // Each test gets a fresh instance, so nothing needs resetting in setUp. Linux runs setUp off the main actor.
    private let secrets = InMemorySecretStore()
    private lazy var store = ComposioCredentialStore(store: secrets)
    private let log = RequestLog()
    private var requests: [URLRequest] { log.items }
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    /// Answers like Composio's authorization server.
    private func api(expiresIn: Int = 3600, refreshRotates: Bool = true, accessToken: String = "access-1", using store: ComposioCredentialStore? = nil) -> ComposioAPI {
        let log = log
        return ComposioAPI(store: store ?? self.store, transport: { request in
            log.add(request)
            let path = request.url?.path ?? ""
            func reply(_ object: [String: Any], _ status: Int = 200) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status) }
            switch path {
            case "/.well-known/oauth-protected-resource": return reply(["authorization_servers": ["https://auth.composio.dev"]])
            case "/.well-known/oauth-authorization-server":
                return reply(["authorization_endpoint": "https://auth.composio.dev/authorize", "token_endpoint": "https://auth.composio.dev/token",
                              "registration_endpoint": "https://auth.composio.dev/register"])
            case "/register": return reply(["client_id": "client-1"])
            case "/token":
                let fields = ComposioTests.fields(request)
                if fields["grant_type"] == "refresh_token" {
                    return reply(["access_token": "access-2", "expires_in": expiresIn] .merging(refreshRotates ? ["refresh_token": "refresh-2"] : [:]) { $1 })
                }
                return reply(["access_token": accessToken, "refresh_token": "refresh-1", "expires_in": expiresIn])
            case "/mcp":
                // Composio's MCP server: it lists one tool and answers a call with the credential it was sent.
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                let sent = request.value(forHTTPHeaderField: "Authorization") ?? request.value(forHTTPHeaderField: "x-consumer-api-key") ?? ""
                switch body["method"] as? String {
                case "tools/list": return reply(["jsonrpc": "2.0", "id": 2, "result": ["tools": [["name": "COMPOSIO_SEARCH_TOOLS", "inputSchema": ["type": "object"]]]]])
                case "tools/call": return reply(["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": "used \(sent)"]], "isError": false]])
                default: return reply(["jsonrpc": "2.0", "id": 1, "result": [String: Any]()])
                }
            default: return reply(["error": "not found"], 404)
            }
        }, now: { [unowned self] in clock })
    }

    nonisolated static func text(_ answer: [String: Any]) -> String? {
        ((answer["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    }

    private final class RequestLog: @unchecked Sendable { // `requests` is touched only under `lock`.
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        var items: [URLRequest] { lock.withLock { requests } }
        func add(_ request: URLRequest) { lock.withLock { requests.append(request) } }
        func clear() { lock.withLock { requests = [] } }
    }

    nonisolated static func fields(_ request: URLRequest) -> [String: String] {
        let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: text.split(separator: "&").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1].removingPercentEncoding ?? parts[1]) : nil
        })
    }

    /// A browser that approves at once: it reads the authorization URL and redirects back with a code and the same state.
    private func approvingBrowser(code: String = "the-code") -> ComposioAPI.Browser {
        ComposioAPI.Browser(redirect: { "http://127.0.0.1:5555/callback" }, authorize: { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "http://127.0.0.1:5555/callback?code=\(code)&state=\(state)")!
        })
    }

    // MARK: S1

    func testSigningInExchangesTheCodeForATokenWithoutCopyingAnything() async throws {
        let composio = api()
        await composio.signIn(browser: approvingBrowser())
        XCTAssertEqual(composio.state, .signedIn(account: "your Composio account"))
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.secret, "access-1")
        XCTAssertEqual(saved.refreshToken, "refresh-1")
        XCTAssertEqual(saved.clientID, "client-1")
        let exchange = try XCTUnwrap(requests.first { $0.url?.path == "/token" })
        let sent = Self.fields(exchange)
        XCTAssertEqual(sent["grant_type"], "authorization_code")
        XCTAssertEqual(sent["code"], "the-code")
        XCTAssertEqual(sent["redirect_uri"], "http://127.0.0.1:5555/callback")
        XCTAssertEqual(ComposioOAuth.challenge(for: try XCTUnwrap(sent["code_verifier"])).count, 43, "the verifier matches the S256 challenge sent earlier")
    }

    func testTheAuthorizationRequestCarriesPKCEAndState() async throws {
        var seen: URL?
        let browser = ComposioAPI.Browser(redirect: { "http://127.0.0.1:5555/callback" }, authorize: { url in
            seen = url
            throw ComposioOAuth.Failure(message: "closed the tab")
        })
        let composio = api()
        await composio.signIn(browser: browser)
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: try XCTUnwrap(seen), resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["client_id"], "client-1")
        XCTAssertEqual(items["resource"], "https://connect.composio.dev/mcp")
        XCTAssertFalse((items["state"] ?? "").isEmpty)
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertEqual(composio.error, "closed the tab")
        XCTAssertNil(store.load())
    }

    func testARedirectWithAnotherStateIsRefused() async {
        let browser = ComposioAPI.Browser(redirect: { "http://127.0.0.1:5555/callback" }, authorize: { _ in URL(string: "http://127.0.0.1:5555/callback?code=x&state=forged")! })
        let composio = api()
        await composio.signIn(browser: browser)
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertNil(store.load())
        XCTAssertFalse(requests.contains { $0.url?.path == "/token" }, "no code is exchanged")
    }

    // MARK: S6

    func testSigningOutRemovesTheCredentialAndEveryAgentsServer() async throws {
        let composio = api()
        await composio.signIn(browser: approvingBrowser())
        XCTAssertTrue(composio.isSignedIn)
        composio.signOut()
        XCTAssertNil(store.load())
        XCTAssertFalse(composio.isSignedIn)
        do {
            _ = try await composio.mcpRequest("tools/list", [:])
            XCTFail("a signed-out account sends nothing to Composio")
        } catch {}
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertNil(try secrets.get(service: ComposioCredentialStore.service, account: ComposioCredentialStore.account))
    }

    func testAnAPIKeyIsKeptInTheStoreAndSentAsAHeader() async throws {
        let composio = api()
        composio.saveAPIKey("  ck_123 \n")
        XCTAssertEqual(composio.state, .signedIn(account: "your API key"))
        XCTAssertEqual(store.load()?.kind, .apiKey)
        let answer = try await composio.mcpRequest("tools/call", ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()])
        XCTAssertEqual(Self.text(answer), "used ck_123")
        XCTAssertNotNil(requests.last { $0.value(forHTTPHeaderField: "x-consumer-api-key") != nil })
    }

    // MARK: S7

    func testAnExpiredTokenIsRenewedWithoutSigningInAgain() async throws {
        clock = Date(timeIntervalSince1970: 1_000_000)
        let composio = api(expiresIn: 3600)
        await composio.signIn(browser: approvingBrowser())
        // A week later, as after a restart: a new object reads the stored credential.
        clock = clock.addingTimeInterval(7 * 24 * 3600)
        let restarted = api()
        await restarted.loadCredential()
        XCTAssertEqual(restarted.state, .signedIn(account: "your Composio account"))
        let renewed = await restarted.renewIfNeeded()
        XCTAssertTrue(renewed)
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.secret, "access-2")
        XCTAssertEqual(saved.refreshToken, "refresh-2")
        XCTAssertGreaterThan(try XCTUnwrap(saved.expiresAt), clock)
        let answer = try await restarted.mcpRequest("tools/call", ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()])
        XCTAssertEqual(Self.text(answer), "used Bearer access-2")
    }

    func testARenewalThatSendsNoNewRefreshTokenKeepsTheOldOne() async throws {
        let composio = api(refreshRotates: false)
        await composio.signIn(browser: approvingBrowser())
        clock = clock.addingTimeInterval(7200)
        await composio.renewIfNeeded()
        XCTAssertEqual(store.load()?.refreshToken, "refresh-1")
        XCTAssertEqual(store.load()?.secret, "access-2")
    }

    func testAValidTokenIsNotRenewed() async {
        let composio = api()
        await composio.signIn(browser: approvingBrowser())
        let before = requests.count
        await composio.renewIfNeeded()
        XCTAssertEqual(requests.count, before)
    }

    func testAFailedRenewalAsksToSignInAgain() async {
        store.save(ComposioCredential(kind: .signIn, secret: "old", refreshToken: "r", expiresAt: clock.addingTimeInterval(-10), clientID: "c",
                                      tokenEndpoint: URL(string: "https://auth.composio.dev/token")))
        let again = ComposioAPI(store: store, transport: { _ in (Data("{\"error\":\"invalid_grant\"}".utf8), 400) }, now: { [unowned self] in clock })
        let renewed = await again.renewIfNeeded()
        XCTAssertFalse(renewed)
        XCTAssertEqual(again.error, "Composio sign-in expired. Sign in again.")
    }

    // MARK: S5

    func testNoSessionIsGivenAComposioServerOrItsCredential() async throws {
        let composio = api()
        await composio.signIn(browser: approvingBrowser())
        let saved = ACPBackend.defaultMCPServers
        defer { ACPBackend.defaultMCPServers = saved }
        let ironpet: JSON = ["name": "ironpet", "command": "/x", "args": ["mcp"], "env": [] as [JSON]]
        ACPBackend.defaultMCPServers = { [ironpet] }

        let chat = ACPBackend(agent: AgentCatalog.all[0], spawner: POSIXProcessSpawner())
        let job = ACPBackend(agent: AgentCatalog.all[0], spawner: POSIXProcessSpawner())
        job.mcpServers = MCPEndpoint.jobScoped(ACPBackend.defaultMCPServers())
        for backend in [chat, job] {
            XCTAssertEqual(backend.sessionMCPServers.compactMap { $0["name"] as? String }, ["ironpet"])
            let json = String(decoding: (try? JSONSerialization.data(withJSONObject: backend.sessionMCPServers)) ?? Data(), as: UTF8.self)
            XCTAssertFalse(json.contains("access-1"))
            backend.shutdown()
        }
    }

    func testIronpetsServerListsComposioToolsAndForwardsCalls() async throws {
        let composio = api()
        await composio.signIn(browser: approvingBrowser())
        func ask(_ message: [String: Any]) async throws -> [String: Any] {
            let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, composio: composio)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        }
        let list = try await ask(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let names = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("COMPOSIO_SEARCH_TOOLS"))
        XCTAssertTrue(names.contains("automations_list"), "ironpet's own tools stay")
        let call = try await ask(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()]])
        XCTAssertEqual(Self.text(call), "used Bearer access-1")
    }

    // MARK: S3

    func testARenewalDuringASessionReachesTheNextCallAndAResumedSession() async throws {
        clock = Date(timeIntervalSince1970: 1_000_000)
        let composio = api(expiresIn: 3600)
        await composio.signIn(browser: approvingBrowser())
        func call() async throws -> String? {
            let message: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "COMPOSIO_SEARCH_TOOLS", "arguments": [String: Any]()]]
            let reply = await MCPEndpoint.handle(try JSONSerialization.data(withJSONObject: message), automations: nil, tasks: nil, composio: composio)
            return Self.text(try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any]))
        }
        let before = try await call()
        XCTAssertEqual(before, "used Bearer access-1")
        // The session stays open while the token expires. The server renews it on the next call, and nothing in the session changes.
        clock = clock.addingTimeInterval(7200)
        let during = try await call()
        XCTAssertEqual(during, "used Bearer access-2")
        // A resumed session starts a new bridge against the same server, which has no token of its own to go stale.
        let resumed = try await call()
        XCTAssertEqual(resumed, "used Bearer access-2")
    }

    func testAnAgentWithoutHTTPMCPKeepsOnlyTheStdioServers() {
        let servers: [JSON] = [["name": "ironpet", "command": "/x"], ["type": "http", "name": "composio", "url": "https://connect.composio.dev/mcp"]]
        XCTAssertEqual(ACPBackend.supported(servers, by: ["mcpCapabilities": ["http": false]]).count, 1)
        XCTAssertEqual(ACPBackend.supported(servers, by: ["mcpCapabilities": ["http": true]]).count, 2)
        XCTAssertEqual(ACPBackend.supported(servers, by: [:]).count, 2, "nothing is dropped before the agent reports its capabilities")
    }

    // MARK: S4

    private func composioCall(_ tool: String, _ input: JSON) -> ACPToolCall {
        ACPToolCall(id: "1", title: "mcp__composio__\(tool)", kind: "other", rawInput: input, toolName: "mcp__composio__\(tool)")
    }

    private func execute(_ slugs: String...) -> ACPToolCall {
        composioCall("COMPOSIO_MULTI_EXECUTE_TOOL", ["tools": slugs.map { ["tool_slug": $0, "arguments": ["to": "ana@example.com"]] as JSON }])
    }

    func testComposioToolsServedByIronpetKeepTheApprovalRule() {
        for name in ["mcp__ironpet__COMPOSIO_MULTI_EXECUTE_TOOL", "COMPOSIO_MULTI_EXECUTE_TOOL"] {
            let call = ACPToolCall(id: "1", title: name, kind: "fetch", rawInput: ["tools": [["tool_slug": "GMAIL_SEND_EMAIL", "arguments": [String: Any]()] as JSON]], toolName: name)
            guard case .ask = ApprovalRules.policy(for: call) else { return XCTFail("\(name) asks for a send") }
        }
        let lookup = ACPToolCall(id: "2", title: "mcp__ironpet__COMPOSIO_SEARCH_TOOLS", kind: "other", rawInput: [String: Any](), toolName: "mcp__ironpet__COMPOSIO_SEARCH_TOOLS")
        XCTAssertEqual(ApprovalRules.policy(for: lookup), .allow)
    }

    func testSendPostDeleteAndPayActionsAskAndReadsAndDraftsDoNot() {
        for slug in ["GMAIL_SEND_EMAIL", "GMAIL_SEND_DRAFT", "SLACK_SEND_MESSAGE", "SLACK_POST_MESSAGE", "GMAIL_DELETE_MESSAGE", "GOOGLEDRIVE_DELETE_FILE",
                     "STRIPE_PAY_INVOICE", "STRIPE_CREATE_PAYMENT_INTENT_AND_CHARGE", "GMAIL_REPLY_TO_THREAD"] {
            guard case .ask(let title, let detail) = ApprovalRules.policy(for: execute(slug)) else { return XCTFail("\(slug) asks") }
            XCTAssertTrue(title.contains(slug), title)
            XCTAssertTrue(detail.contains("ana@example.com"), "the card shows what would be sent")
        }
        for slug in ["GMAIL_FETCH_EMAILS", "GMAIL_LIST_THREADS", "GOOGLECALENDAR_FIND_EVENT", "GMAIL_CREATE_EMAIL_DRAFT", "SLACK_SEARCH_MESSAGES"] {
            XCTAssertEqual(ApprovalRules.policy(for: execute(slug)), .allow, slug)
        }
    }

    func testAnAgentLabellingAComposioSendAsFetchStillAsks() {
        var call = execute("GMAIL_SEND_EMAIL")
        call.kind = "fetch"
        guard case .ask = ApprovalRules.policy(for: call) else { return XCTFail("the kind must not allow a send") }
    }

    func testOneRiskyActionInABatchMakesTheWholeBatchAsk() {
        guard case .ask = ApprovalRules.policy(for: execute("GMAIL_FETCH_EMAILS", "GMAIL_SEND_EMAIL")) else { return XCTFail("a batch with a send asks") }
    }

    func testAnActionThatIsNeitherAReadNorADraftAsks() {
        guard case .ask = ApprovalRules.policy(for: execute("GOOGLECALENDAR_CREATE_EVENT")) else { return XCTFail("an unknown action asks") }
        guard case .ask = ApprovalRules.policy(for: composioCall("COMPOSIO_MULTI_EXECUTE_TOOL", [:])) else { return XCTFail("an empty batch asks") }
        guard case .ask = ApprovalRules.policy(for: composioCall("COMPOSIO_REMOTE_BASH_TOOL", ["command": "curl"])) else { return XCTFail("remote code asks") }
    }

    func testLookupToolsRunWithoutAsking() {
        for tool in ["COMPOSIO_SEARCH_TOOLS", "COMPOSIO_GET_TOOL_SCHEMAS", "COMPOSIO_MANAGE_CONNECTIONS"] {
            XCTAssertEqual(ApprovalRules.policy(for: composioCall(tool, [:])), .allow, tool)
        }
    }

    func testAnotherServerNamedLikeComposioToolsKeepsTheOrdinaryRule() {
        let call = ACPToolCall(id: "1", title: "mcp__other__COMPOSIO_MULTI_EXECUTE_TOOL", kind: "other", toolName: "mcp__other__COMPOSIO_MULTI_EXECUTE_TOOL")
        guard case .ask = ApprovalRules.policy(for: call) else { return XCTFail("a write tool of another server asks") }
    }

    // MARK: S3

    func testAConnectLinkInAToolResultBecomesChatText() throws {
        let result = #"{"data":{"results":[{"toolkit":"slack","status":"initiated","redirect_url":"https://connect.composio.dev/link/lk_abc"}]}}"#
        let update: JSON = ["toolCallId": "1", "content": [["type": "content", "content": ["type": "text", "text": result]]]]
        let link = try XCTUnwrap(ComposioConnectLink.find(inUpdate: update).first)
        XCTAssertEqual(link.app, "Slack")
        XCTAssertEqual(link.url.absoluteString, "https://connect.composio.dev/link/lk_abc")
        XCTAssertTrue(link.markdown.contains("[Approve in Composio](https://connect.composio.dev/link/lk_abc)"))
        XCTAssertTrue(link.markdown.hasPrefix("Connect Slack"))
    }

    func testOnlyComposioAddressesCountAsConnectLinks() {
        XCTAssertTrue(ComposioConnectLink.find(in: #"{"redirect_url":"https://evil.example/link"}"#).isEmpty)
        XCTAssertTrue(ComposioConnectLink.find(in: #"{"redirect_url":"http://connect.composio.dev/link"}"#).isEmpty)
        XCTAssertTrue(ComposioConnectLink.find(in: #"{"redirect_url":"https://notcomposio.dev/x"}"#).isEmpty)
        XCTAssertTrue(ComposioConnectLink.find(in: "plain text").isEmpty)
    }

    /// A fake Composio MCP server: Gmail is connected, Slack is not and comes back with a link.
    private func appsServer(requested: @escaping @Sendable ([String]) -> Void = { _ in }) -> ComposioAPI {
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        return ComposioAPI(store: store, transport: { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            func reply(_ result: [String: Any]) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200) }
            guard body["method"] as? String == "tools/call" else { return reply([:]) }
            let arguments = (body["params"] as? [String: Any])?["arguments"] as? [String: Any] ?? [:]
            let toolkits = arguments["toolkits"] as? [String] ?? []
            requested(toolkits)
            var results: [String: Any] = [:]
            for slug in toolkits {
                results[slug] = slug == "gmail" ? ["status": "ACTIVE"] : ["status": "INITIATED", "redirect_url": "https://connect.composio.dev/link/lk_\(slug)"]
            }
            let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
            return reply(["content": [["type": "text", "text": text]], "isError": false])
        })
    }

    func testEveryListedAppIsConnectedOrHasALinkToConnectIt() async throws {
        let box = RequestLog()
        let composio = appsServer(requested: { _ in box.add(URLRequest(url: URL(string: "https://x")!)) })
        await composio.refreshApps()
        XCTAssertEqual(composio.apps.map(\.slug), ComposioMCPClient.catalog.map(\.slug), "one row per app, in the catalog's order")
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
        XCTAssertNil(composio.apps.first { $0.slug == "gmail" }?.connectURL)
        for app in composio.apps where !app.connected { XCTAssertNotNil(app.connectURL, "\(app.slug) can be connected") }
        XCTAssertEqual(composio.apps.filter(\.connected).map(\.slug), ["gmail"])
        XCTAssertEqual(box.items.count, 1, "one call for the whole list")
    }

    func testConnectUsesTheLinkTheStatusCheckBroughtBack() async throws {
        let composio = appsServer()
        await composio.refreshApps()
        let url = try await composio.connect("Slack")
        XCTAssertEqual(url.absoluteString, "https://connect.composio.dev/link/lk_slack")
    }

    func testAnErrorFromComposioReachesSettingsAsItIs() async {
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let composio = ComposioAPI(store: store, transport: { _ in
            let result: [String: Any] = ["content": [["type": "text", "text": "Monthly tool call limit reached"]], "isError": true]
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
        await composio.refreshApps()
        XCTAssertEqual(composio.error, "Monthly tool call limit reached")
    }

    // MARK: Connected state and account name (#774)

    private func jwt(_ claims: [String: Any]) -> String {
        let payload = (try? JSONSerialization.data(withJSONObject: claims)) ?? Data()
        let body = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30.\(body).sig"
    }

    /// A Composio MCP server that answers every tool call with `text`, or with a transport error when `text` is nil.
    private func answering(_ text: String?, credential: ComposioCredential = ComposioCredential(kind: .apiKey, secret: "ck")) -> ComposioAPI {
        store.save(credential)
        return ComposioAPI(store: store, transport: { request in
            if text == nil { throw URLError(.notConnectedToInternet) }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            var result: [String: Any] = [:]
            if body["method"] as? String == "tools/call" { result = ["content": [["type": "text", "text": text ?? ""]], "isError": false] }
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
    }

    func testTheAccountRowShowsTheEmailInTheSignInToken() async throws {
        let token = jwt(["email": "ada@example.com", "sub": "u1"])
        XCTAssertEqual(ComposioCredential.email(inToken: token), "ada@example.com")
        XCTAssertNil(ComposioCredential.email(inToken: "access-1"))
        let composio = answering(#"{"data":{"results":{"gmail":{"status":"ACTIVE"}}}}"#,
                                 credential: ComposioCredential(kind: .signIn, secret: token, expiresAt: Date().addingTimeInterval(3600)))
        await composio.loadCredential()
        await composio.refreshApps()
        XCTAssertEqual(composio.state, .signedIn(account: "ada@example.com"), "a credential saved before the fix gets its label on the next refresh")
        XCTAssertEqual(store.load()?.account, "ada@example.com")
    }

    func testTheAccountRowShowsTheNameTheAnswerReports() async {
        let composio = answering(#"{"data":{"current_user_info":{"email":"bob@example.com"},"results":{"gmail":{"status":"ACTIVE"}}}}"#)
        await composio.refreshApps()
        XCTAssertEqual(composio.state, .signedIn(account: "bob@example.com"))
    }

    func testGmailActiveInAnyKnownShapeIsConnectedWithItsAccount() throws {
        let shapes = [
            #"{"data":{"results":{"gmail":{"status":"ACTIVE","connected_account":{"email":"ada@example.com"}}}}}"#,
            #"{"results":{"gmail":{"has_active_connection":true,"redirect_url":null,"current_user_info":{"email":"ada@example.com"}}}}"#,
            #"{"data":{"results":[{"toolkit":"gmail","connected_accounts":[{"id":"ca_1","status":"ACTIVE","alias":"ada@example.com"}]}]}}"#,
            #"{"data":{"data":{"results":[{"toolkit":{"slug":"Gmail"},"status":"active","word_id":"ada@example.com"}]}}}"#,
        ]
        for text in shapes {
            let found = try ComposioMCPClient.connections(in: text, requested: ComposioMCPClient.catalog)
            let gmail = try XCTUnwrap(found.apps.first { $0.slug == "gmail" }, text)
            XCTAssertTrue(gmail.connected, text)
            XCTAssertEqual(gmail.account, "ada@example.com", text)
            XCTAssertNil(gmail.connectURL, text)
        }
    }

    func testAnAppThatIsAbsentOrNotActiveStaysNotConnected() throws {
        let text = #"{"data":{"results":{"gmail":{"status":"ACTIVE"},"slack":{"status":"INITIATED","redirect_url":"https://connect.composio.dev/link/lk_s"},"github":{"status":"EXPIRED"},"notion":{"has_active_connection":false}}}}"#
        let found = try ComposioMCPClient.connections(in: text, requested: ComposioMCPClient.catalog)
        XCTAssertEqual(found.apps.filter(\.connected).map(\.slug), ["gmail"])
        XCTAssertEqual(found.apps.first { $0.slug == "slack" }?.connectURL?.absoluteString, "https://connect.composio.dev/link/lk_s")
        XCTAssertEqual(found.apps.count, ComposioMCPClient.catalog.count)
    }

    func testRefreshAfterConnectingInTheBrowserShowsTheAppConnected() async {
        let before = answering(#"{"data":{"results":{"gmail":{"status":"INITIATED","redirect_url":"https://connect.composio.dev/link/lk_g"}}}}"#)
        await before.refreshApps()
        XCTAssertEqual(before.apps.first { $0.slug == "gmail" }?.connected, false)
        let after = answering(#"{"data":{"results":{"gmail":{"status":"ACTIVE"}}}}"#)
        await after.refreshApps()
        XCTAssertEqual(after.apps.first { $0.slug == "gmail" }?.connected, true)
    }

    func testAnAnswerWithNoKnownAppsIsAnErrorNotEveryAppNotConnected() async {
        for text in [#"{"data":{"message":"ok"}}"#, "not json", #"{"successful":false,"error":"x"}"#] {
            let composio = answering(text)
            await composio.refreshApps()
            XCTAssertTrue(composio.apps.isEmpty, text)
            XCTAssertEqual(composio.error, "IronPet could not read which apps are connected. Press Refresh to try again.", text)
        }
    }

    func testAFailingTransportShowsAnErrorAndClearsTheOldList() async {
        let composio = answering(nil)
        await composio.refreshApps()
        XCTAssertTrue(composio.apps.isEmpty)
        XCTAssertNotNil(composio.error)
    }

    /// The shape of a real answer: the top-level status stays "initiated" with a link, and `accounts` lists the accounts with their own status.
    private static let realShape = #"{"successful":true,"data":{"results":{"gmail":{"toolkit":"gmail","status":"initiated","redirect_url":"https://connect.composio.dev/link/lk_x","accounts":[{"id":"ca_1","status":"active","is_default":true,"account_type":"x"},{"id":"ca_2","status":"initiated","is_default":false}]},"googlecalendar":{"toolkit":"googlecalendar","status":"initiated","redirect_url":"https://connect.composio.dev/link/lk_y","accounts":[{"id":"ca_3","status":"initializing"}]}}}}"#

    func testAnAppWithAnActiveAccountIsConnectedWhateverItsTopLevelStatusSays() throws {
        let found = try ComposioMCPClient.connections(in: Self.realShape, requested: ComposioMCPClient.catalog)
        XCTAssertEqual(found.apps.filter(\.connected).map(\.slug), ["gmail"])
        XCTAssertNil(found.apps.first { $0.slug == "gmail" }?.connectURL)
        XCTAssertNotNil(found.apps.first { $0.slug == "googlecalendar" }?.connectURL, "an account that is only initializing is not connected")
    }

    func testAListAnswerWithNoResultsMeansNothingIsConnected() throws {
        let found = try ComposioMCPClient.connections(in: #"{"successful":true,"data":{"results":{}}}"#, requested: ComposioMCPClient.catalog)
        XCTAssertEqual(found.apps.count, ComposioMCPClient.catalog.count)
        XCTAssertTrue(found.apps.allSatisfy { !$0.connected })
    }

    func testRefreshOnlyListsAndNeverInitiatesConnections() async throws {
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let sent = RequestLog()
        let composio = ComposioAPI(store: store, transport: { request in
            sent.add(request)
            let result: [String: Any] = ["content": [["type": "text", "text": ComposioTests.realShape]], "isError": false]
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
        await composio.refreshApps()
        let call = try XCTUnwrap(sent.items.compactMap { try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any] }
            .first { $0["method"] as? String == "tools/call" })
        let params = try XCTUnwrap(call["params"] as? [String: Any])
        XCTAssertEqual(params["name"] as? String, "COMPOSIO_MANAGE_CONNECTIONS")
        let arguments = try XCTUnwrap(params["arguments"] as? [String: Any])
        XCTAssertEqual(arguments["action"] as? String, "list")
        XCTAssertNil(arguments["reinitiate_all"])
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
    }

    // MARK: S6

    func testSigningInSavesTheCredentialWithItsAccount() async throws {
        let composio = api(accessToken: jwt(["email": "ada@example.com"]))
        await composio.signIn(browser: approvingBrowser())
        XCTAssertEqual(composio.state, .signedIn(account: "ada@example.com"))
        let saved = try XCTUnwrap(store.load(), "the credential is in the store")
        XCTAssertEqual(saved.account, "ada@example.com")
        let reopened = ComposioAPI(store: store, transport: { _ in (Data(), 404) })
        await reopened.loadCredential()
        XCTAssertEqual(reopened.state, .signedIn(account: "ada@example.com"))
    }

    /// A store that says it saved and keeps nothing, like a Keychain that dropped the write.
    private struct ForgetfulSecrets: SecretStore {
        func get(service: String, account: String) throws -> Data? { nil }
        func set(_ value: Data, service: String, account: String) throws {}
        func delete(service: String, account: String) throws {}
    }

    func testSettingsNeverShowsSignedInWhenNothingWasSaved() async {
        let composio = api(using: ComposioCredentialStore(store: ForgetfulSecrets()))
        await composio.signIn(browser: approvingBrowser())
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertNotNil(composio.error)
        let key = ComposioAPI(store: ComposioCredentialStore(store: ForgetfulSecrets()), transport: { _ in (Data(), 404) })
        key.saveAPIKey("ck")
        XCTAssertEqual(key.state, .signedOut)
        XCTAssertNotNil(key.error)
    }

    // MARK: Disconnect

    /// Answers the REST calls like Composio: Gmail has one active account `ca_1`. `deleteStatus` is what DELETE answers.
    private func restServer(deleteStatus: Int = 200, fail: Bool = false) -> ComposioAPI {
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let log = log
        let deleted = RequestLog()
        return ComposioAPI(store: store, transport: { request in
            log.add(request)
            if fail { throw URLError(.notConnectedToInternet) }
            func json(_ object: [String: Any], _ status: Int = 200) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status) }
            if request.url?.host == "backend.composio.dev" {
                if request.httpMethod == "DELETE" { if deleteStatus < 300 { deleted.add(request) }; return json(["success": true], deleteStatus) }
                let gone = !deleted.items.isEmpty
                return json(["items": gone ? [] : [["id": "ca_1", "status": "ACTIVE", "toolkit": ["slug": "gmail"]]]])
            }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            guard body["method"] as? String == "tools/call" else { return json(["jsonrpc": "2.0", "id": 1, "result": [String: Any]()]) }
            let toolkits = ((body["params"] as? [String: Any])?["arguments"] as? [String: Any])?["toolkits"] as? [String] ?? []
            var results: [String: Any] = [:]
            for slug in toolkits {
                results[slug] = slug == "gmail" && deleted.items.isEmpty ? ["status": "ACTIVE"] : ["status": "INITIATED", "redirect_url": "https://connect.composio.dev/link/lk_\(slug)"]
            }
            let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
            return json(["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": text]], "isError": false]])
        })
    }

    func testDisconnectDeletesTheConnectedAccountWithTheAPIKeyAndRefreshesTheList() async throws {
        let composio = restServer()
        await composio.loadCredential()
        await composio.refreshApps()
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
        try await composio.disconnect("gmail")
        let rest = requests.filter { $0.url?.host == "backend.composio.dev" }
        let delete = try XCTUnwrap(rest.first { $0.httpMethod == "DELETE" })
        XCTAssertEqual(delete.url?.path, "/api/v3/connected_accounts/ca_1")
        XCTAssertEqual(delete.value(forHTTPHeaderField: "x-api-key"), "ck")
        XCTAssertEqual(rest.first?.httpMethod, "GET")
        XCTAssertEqual(rest.first?.url?.path, "/api/v3/connected_accounts")
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, false, "the row shows Connect again")
    }

    func testSignedInUsersCannotDisconnectInTheAppAndNothingIsSent() async {
        store.save(ComposioCredential(kind: .signIn, secret: "token", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600)))
        let composio = ComposioAPI(store: store, transport: { [log] request in log.add(request); return (Data(), 200) })
        XCTAssertFalse(composio.canDisconnectInApp, "Settings opens platform.composio.dev for this credential")
        do { try await composio.disconnect("gmail"); XCTFail("should throw") } catch {}
        XCTAssertTrue(requests.isEmpty)
    }

    func testAFailedDeleteKeepsTheAppConnectedAndShowsAnError() async throws {
        let composio = restServer(deleteStatus: 500)
        await composio.loadCredential()
        await composio.refreshApps()
        do { try await composio.disconnect("gmail"); XCTFail("should throw") } catch {
            XCTAssertFalse(error.localizedDescription.contains("ck"), "the key is not in the message")
            XCTAssertTrue(error.localizedDescription.contains("500"))
        }
        XCTAssertEqual(composio.apps.first { $0.slug == "gmail" }?.connected, true)
    }

    func testANetworkErrorWhileDisconnectingThrowsInsteadOfCrashing() async {
        let composio = restServer(fail: true)
        await composio.loadCredential()
        do { try await composio.disconnect("gmail"); XCTFail("should throw") } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Could not reach Composio"))
        }
    }

    // MARK: Keychain access at launch

    /// Records the thread of every read, and answers "needs the user" when a read does not allow a prompt.
    private final class LaunchStore: SecretStore, @unchecked Sendable { // `reads` is touched only under `lock`.
        private let lock = NSLock()
        private var reads: [(onMain: Bool, allowingPrompt: Bool)] = []
        var needsUser = false
        var onMainThreadReads: Int { lock.withLock { reads.filter(\.onMain).count } }
        var count: Int { lock.withLock { reads.count } }
        func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }
        func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
            lock.withLock { reads.append((Thread.isMainThread, allowingPrompt)) }
            if needsUser, !allowingPrompt { throw SecretStoreError.interactionNeeded }
            return Data("stored".utf8)
        }
        func set(_ value: Data, service: String, account: String) throws {}
        func delete(service: String, account: String) throws {}
    }

    func testCreatingTheAPIReadsNoSecret() {
        let recording = LaunchStore()
        _ = ComposioAPI(store: ComposioCredentialStore(store: recording), transport: { _ in (Data(), 404) })
        XCTAssertEqual(recording.count, 0)
    }

    func testTheCredentialIsReadOffTheMainThread() async {
        store.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let recording = RecordingMainStore(wrapping: secrets)
        let composio = ComposioAPI(store: ComposioCredentialStore(store: recording), transport: { _ in (Data(), 404) })
        await composio.loadCredential()
        XCTAssertEqual(composio.state, .signedIn(account: "your API key"))
        XCTAssertEqual(recording.mainThreadReads, 0)
        XCTAssertGreaterThan(recording.reads, 0)
    }

    private final class RecordingMainStore: SecretStore, @unchecked Sendable { // The counters are touched only under `lock`.
        private let lock = NSLock()
        private let inner: SecretStore
        private var main = 0
        private var all = 0
        init(wrapping inner: SecretStore) { self.inner = inner }
        var mainThreadReads: Int { lock.withLock { main } }
        var reads: Int { lock.withLock { all } }
        func get(service: String, account: String) throws -> Data? {
            lock.withLock { all += 1; if Thread.isMainThread { main += 1 } }
            return try inner.get(service: service, account: account)
        }
        func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
        func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
    }

    // MARK: Apps step of the onboarding

    /// A browser whose sign-in page never comes back until the test lets it, the way a closed tab behaves.
    private func stalledBrowser(_ gate: Gate) -> ComposioAPI.Browser {
        ComposioAPI.Browser(redirect: { "http://127.0.0.1:1/callback" }, authorize: { _ in try await gate.wait() })
    }

    func testClosingTheBrowserAndCancellingLeavesSignInWithNoError() async throws {
        let composio = api()
        let gate = Gate()
        let attempt = Task { await composio.signIn(browser: stalledBrowser(gate)) }
        while composio.state != .signingIn || requests.count < 3 { await Task.yield() }
        XCTAssertEqual(composio.state, .signingIn)

        composio.cancelSignIn()
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertNil(composio.error)

        // The abandoned wait ends later with the browser's timeout. It must not bring an error back.
        gate.fail("The Composio sign-in was not finished in time.")
        await attempt.value
        XCTAssertEqual(composio.state, .signedOut)
        XCTAssertNil(composio.error)
        let step = OnboardingApps(state: composio.state, apps: composio.apps)
        XCTAssertFalse(step.signedIn)
        XCTAssertFalse(step.signingIn)
        XCTAssertNil(composio.error)
    }

    func testACancelledSignInDoesNotSpoilTheNextOne() async throws {
        let composio = api()
        let gate = Gate()
        let first = Task { await composio.signIn(browser: stalledBrowser(gate)) }
        while composio.state != .signingIn || requests.count < 3 { await Task.yield() }
        composio.cancelSignIn()
        await composio.signIn(browser: ComposioAPI.Browser(redirect: { "http://127.0.0.1:2/callback" }, authorize: { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "http://127.0.0.1:2/callback?code=abc&state=\(state)")!
        }))
        guard case .signedIn = composio.state else { return XCTFail("the second sign-in should finish") }
        gate.fail("late")
        await first.value
        guard case .signedIn = composio.state else { return XCTFail("the abandoned attempt changed the state") }
    }
}

/// Lets a test hold a suspended call and end it with an error.
private final class Gate: @unchecked Sendable { // `continuation` is touched only under `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var failure: String?

    func wait() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            defer { lock.unlock() }
            if let failure { continuation.resume(throwing: ComposioOAuth.Failure(message: failure)) } else { self.continuation = continuation }
        }
    }

    func fail(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        failure = message
        continuation?.resume(throwing: ComposioOAuth.Failure(message: message))
        continuation = nil
    }
}
