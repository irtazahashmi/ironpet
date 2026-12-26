@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// The Connect apps catalogue: the connect flow (S1, S2), the tiles and rows (S3, S4, S6, S8), the custom server form (S5), Disconnect
/// (S7), the chat link (S9), the first-run tiles (S10) and the footer (S11). Every network call is a fake, so no test needs an account.
@MainActor
final class ConnectCatalogueTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable { // touched only under `lock`.
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    /// Composio: the sign-in endpoints and one MCP tool that lists, adds and removes app accounts. It records every host it was asked.
    private final class ComposioFake: @unchecked Sendable { // `hosts` and `active` are touched only under `lock`.
        private let lock = NSLock()
        private var hostList: [String] = []
        private var activeSlugs: Set<String> = []
        var hosts: [String] { lock.withLock { hostList } }
        func activate(_ slug: String) { lock.withLock { _ = activeSlugs.insert(slug) } }

        func transport() -> ComposioOAuth.Transport {
            { [self] request in
                lock.withLock { hostList.append(request.url?.host ?? "") }
                func reply(_ object: [String: Any], _ status: Int = 200) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status) }
                switch request.url?.path ?? "" {
                case "/.well-known/oauth-protected-resource": return reply(["authorization_servers": ["https://auth.composio.dev"]])
                case "/.well-known/oauth-authorization-server":
                    return reply(["authorization_endpoint": "https://auth.composio.dev/authorize", "token_endpoint": "https://auth.composio.dev/token",
                                  "registration_endpoint": "https://auth.composio.dev/register"])
                case "/register": return reply(["client_id": "client-1"])
                case "/token": return reply(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
                default:
                    let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                    let arguments = (body["params"] as? [String: Any])?["arguments"] as? [String: Any] ?? [:]
                    var results: [String: Any] = [:]
                    for raw in arguments["toolkits"] as? [Any] ?? [] {
                        let item = (raw as? [String: Any]) ?? ["name": raw, "action": "add"]
                        guard let slug = item["name"] as? String else { continue }
                        switch item["action"] as? String ?? "add" {
                        case "list":
                            let on = lock.withLock { activeSlugs.contains(slug) }
                            results[slug] = ["toolkit": slug, "status": on ? "active" : "initiated",
                                             "accounts": on ? [["id": "\(slug)_1", "status": "active", "user_info": ["email": "ada@example.com"]]] : []]
                        case "remove":
                            lock.withLock { _ = activeSlugs.remove(slug) }
                            results[slug] = ["successful": true]
                        default:
                            // The user approves the link at once, so the first check after it finds the app connected.
                            lock.withLock { _ = activeSlugs.insert(slug) }
                            results[slug] = ["toolkit": slug, "status": "initiated", "redirect_url": "https://connect.composio.dev/link/lk_\(slug)"]
                        }
                    }
                    let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
                    return reply(["jsonrpc": "2.0", "id": 2, "result": ["content": [["type": "text", "text": text]], "isError": false]])
                }
            }
        }
    }

    /// An MCP server with an OAuth sign-in in front, and its tool list. `tokenAccepted` of "" accepts any request, and `failing` refuses.
    private final class ServerFake: @unchecked Sendable { // `log` is touched only under `lock`.
        private let lock = NSLock()
        private var log: [URLRequest] = []
        var failing = false
        var hosts: [String] { lock.withLock { log.map { $0.url?.host ?? "" } } }

        func transport() -> MCPHTTPClient.Transport {
            { [self] request in
                lock.withLock { log.append(request) }
                func json(_ object: [String: Any], _ status: Int = 200) -> MCPHTTPResponse {
                    MCPHTTPResponse(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status: status)
                }
                switch request.url?.path ?? "" {
                case "/.well-known/oauth-protected-resource/mcp": return json(["authorization_servers": ["https://auth.example.com"]])
                case "/.well-known/oauth-authorization-server":
                    return request.url?.host == "auth.example.com"
                        ? json(["authorization_endpoint": "https://auth.example.com/authorize", "token_endpoint": "https://auth.example.com/token",
                                "registration_endpoint": "https://auth.example.com/register", "revocation_endpoint": "https://auth.example.com/revoke"])
                        : json([:], 404)
                case "/register": return json(["client_id": "client-1"], 201)
                case "/token": return json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
                case "/revoke": return MCPHTTPResponse(data: Data(), status: 200)
                default:
                    if lock.withLock({ failing }) { return MCPHTTPResponse(data: Data(#"{"error":"unauthorized"}"#.utf8), status: 401) }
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
        }
    }

    private let composioFake = ComposioFake()
    private let serverFake = ServerFake()
    private let secrets = InMemorySecretStore()

    private var catalog: ComposioCatalog {
        ComposioCatalog(json: """
        [{"slug":"gmail","name":"Gmail","sign_in":"browser","order":0,"category":"Mail"},
         {"slug":"slack","name":"Slack","sign_in":"browser","order":1,"category":"Mail"},
         {"slug":"notion","name":"Notion","sign_in":"browser","order":2,"category":"Docs","route":"direct","url":"https://mcp.example.com/mcp"},
         {"slug":"linear","name":"Linear","sign_in":"browser","order":3,"category":"Docs","route":"direct","url":"https://mcp.example.com/mcp"},
         {"slug":"basecamp","name":"Basecamp","sign_in":"api_key"}]
        """)
    }

    private var browser: ComposioAccount.Browser {
        ComposioAccount.Browser(redirect: { "http://127.0.0.1:5000/callback" }, authorize: { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "http://127.0.0.1:5000/callback?code=code-1&state=\(state)")!
        })
    }

    private func composio(signedIn: Bool = false, store: ComposioCredentialStore? = nil) -> ComposioAPI {
        let store = store ?? ComposioCredentialStore(store: InMemorySecretStore())
        if signedIn { store.save(ComposioCredential(kind: .signIn, secret: "token", account: "ada@example.com")) }
        return ComposioAPI(store: store, transport: composioFake.transport(), catalog: catalog)
    }

    private func connections(_ composio: ComposioAPI, file: URL? = nil) -> ConnectionsAPI {
        ConnectionsAPI(store: ConnectionStore(file: file), secrets: ConnectionSecrets(store: secrets), transport: serverFake.transport(), catalog: catalog, composio: composio)
    }

    private func flow(_ composio: ComposioAPI, _ connections: ConnectionsAPI, opened: Box<[URL]> = Box([])) -> ConnectFlow {
        ConnectFlow(composio: composio, connections: connections, browser: { self.browser }, open: { url in opened.update { $0.append(url) } }, catalog: catalog,
                    pollInterval: .milliseconds(5), timeout: .seconds(2))
    }

    // MARK: S1

    func testFirstComposioConnectShowsTheStepThenGoesOnToTheAppWithoutASecondPress() async throws {
        let composio = composio()
        await composio.loadCredential()
        let opened = Box<[URL]>([])
        let flow = flow(composio, connections(composio), opened: opened)

        await flow.start("gmail")
        XCTAssertEqual(flow.state, .composioStep("gmail"))
        let step = try XCTUnwrap(flow.step)
        XCTAssertTrue(step.body.contains("Composio is a service"), step.body)
        XCTAssertTrue(step.body.contains("holds the access"), step.body)
        XCTAssertEqual(step.continueTitle, "Continue with Composio")
        XCTAssertEqual(step.apiKeyTitle, "Use an API key")
        XCTAssertTrue(opened.value.isEmpty, "nothing opens before the user continues")

        await flow.continueWithComposio()
        XCTAssertEqual(flow.state, .connected("gmail"))
        XCTAssertEqual(opened.value.map(\.absoluteString), ["https://connect.composio.dev/link/lk_gmail"], "Gmail's own page opened, from the same press")
        XCTAssertTrue(composio.isSignedIn)
        let tile = ConnectAppsModel(composio: composio, connections: connections(composio), query: "gmail").results.first { $0.slug == "gmail" }
        XCTAssertEqual(tile?.connected, true)
        XCTAssertEqual(tile?.control, .connected)
    }

    func testAnAPIKeyInTheStepAlsoGoesOnToTheApp() async throws {
        let composio = composio()
        let opened = Box<[URL]>([])
        let flow = flow(composio, connections(composio), opened: opened)
        await flow.start("slack")
        await flow.useAPIKey("  ck_test  ")
        XCTAssertEqual(flow.state, .connected("slack"))
        XCTAssertTrue(composio.usesAPIKey)
        XCTAssertEqual(opened.value.count, 1)
    }

    func testCancellingTheStepOpensNothing() async {
        let composio = composio()
        let opened = Box<[URL]>([])
        let flow = flow(composio, connections(composio), opened: opened)
        await flow.start("gmail")
        flow.cancel()
        XCTAssertEqual(flow.state, .idle)
        XCTAssertFalse(flow.showsStep)
        XCTAssertTrue(opened.value.isEmpty)
        XCTAssertTrue(composioFake.hosts.isEmpty)
    }

    func testASignedInComposioAppSkipsTheStep() async {
        let composio = composio(signedIn: true)
        await composio.loadCredential()
        let flow = flow(composio, connections(composio))
        await flow.start("gmail")
        XCTAssertEqual(flow.state, .connected("gmail"))
    }

    // MARK: S2

    func testADirectAppNeverShowsTheStepAndNeverReachesComposio() async throws {
        let composio = composio()
        let connections = connections(composio)
        let flow = flow(composio, connections)
        await flow.start("linear")
        XCTAssertEqual(flow.state, .connected("linear"))
        XCTAssertNil(flow.step)
        XCTAssertFalse(flow.showsStep)
        XCTAssertFalse(flow.message?.contains("Composio") ?? false)
        XCTAssertTrue(composioFake.hosts.isEmpty, "no request to a Composio host")
        XCTAssertFalse(serverFake.hosts.contains { $0.contains("composio") })
        XCTAssertEqual(connections.connections.map(\.app), ["linear"])
    }

    func testADirectFailureNamesTheAppNotComposio() async {
        let composio = composio()
        let flow = ConnectFlow(composio: composio, connections: connections(composio),
                               browser: { ComposioAccount.Browser(redirect: { throw URLError(.cancelled) }, authorize: { _ in throw URLError(.cancelled) }) },
                               open: { _ in }, catalog: catalog)
        await flow.start("notion")
        guard case .failed("notion", let reason) = flow.state else { return XCTFail("\(flow.state)") }
        XCTAssertFalse(reason.contains("Composio"), reason)
        XCTAssertTrue(composioFake.hosts.isEmpty)
    }

    // MARK: S3

    func testEachTileSaysDirectOrThroughComposio() {
        let model = ConnectAppsModel(signedIn: false, apps: [], catalog: catalog)
        let tiles = Dictionary(uniqueKeysWithValues: model.sections.flatMap(\.tiles).map { ($0.slug, $0) })
        XCTAssertEqual(tiles["gmail"]?.routeLabel, "Through Composio")
        XCTAssertEqual(tiles["notion"]?.routeLabel, "Direct")
        XCTAssertEqual(tiles["gmail"]?.control, .connect, "signed out, Connect still starts the flow")
        XCTAssertEqual(tiles["notion"]?.mark, nil)
    }

    func testAnAppComposioReportsConnectedShowsThroughComposioEvenWhenItsRouteIsDirect() {
        let apps = [ComposioApp(slug: "notion", name: "Notion", connected: true)]
        let model = ConnectAppsModel(signedIn: true, apps: apps, catalog: catalog)
        let tile = model.sections.flatMap(\.tiles).first { $0.slug == "notion" }
        XCTAssertEqual(tile?.routeLabel, "Through Composio")
        XCTAssertEqual(tile?.connected, true)
        XCTAssertEqual(model.connectedRows.map(\.routeLabel), ["Through Composio"])
    }

    // MARK: S4

    func testTheComposioRowAppearsWithASignInOrAKeyAndNamesTheAppsSignOutStops() {
        let apps = [ComposioApp(slug: "gmail", name: "Gmail", connected: true), ComposioApp(slug: "slack", name: "Slack", connected: true)]
        let linear = Connection(app: "linear", name: "Linear", route: .direct, url: URL(string: "https://mcp.example.com/mcp"), auth: .oauth)
        let model = ConnectAppsModel(signedIn: true, apps: apps, account: "ada@example.com", usesAPIKey: false, connections: [linear], catalog: catalog)
        let row = model.composioRow
        XCTAssertEqual(row?.account, "ada@example.com")
        XCTAssertEqual(row?.usesAPIKey, false)
        XCTAssertEqual(row?.appNames, ["Gmail", "Slack"], "Linear connects directly, so signing out does not touch it")
        XCTAssertEqual(row?.signOutMessage, "Gmail and Slack will stop working until you sign in to Composio again.")
        XCTAssertEqual(row?.signOutTitle, "Sign out of Composio?")
        let keyed = ConnectAppsModel(signedIn: true, apps: [], usesAPIKey: true, catalog: catalog).composioRow
        XCTAssertEqual(keyed?.usesAPIKey, true)
        XCTAssertEqual(keyed?.account, "your API key")
        XCTAssertEqual(keyed?.signOutMessage, "No connected app uses Composio. You can sign in again later.")
        XCTAssertNil(ConnectAppsModel(signedIn: false, apps: apps, catalog: catalog).composioRow, "neither a sign-in nor a key")
    }

    func testSignOutRemovesTheRowAndTheComposioApps() async {
        let composio = composio(signedIn: true)
        await composio.loadCredential()
        composioFake.activate("gmail")
        await composio.refreshApps()
        let connections = connections(composio)
        XCTAssertNotNil(ConnectAppsModel(composio: composio, connections: connections).composioRow)
        composio.signOut()
        let model = ConnectAppsModel(composio: composio, connections: connections)
        XCTAssertNil(model.composioRow)
        XCTAssertEqual(model.connectedCount, 0)
    }

    // MARK: S5

    private func form(_ connections: ConnectionsAPI) -> CustomServerForm {
        CustomServerForm(connections: connections, browser: { self.browser })
    }

    func testTestComesBeforeSaveAndAnEditUndoesIt() async throws {
        let connections = connections(composio())
        let form = form(connections)
        XCTAssertFalse(form.canTest)
        XCTAssertFalse(form.canSave)
        form.name = "Team docs"
        form.auth = .token
        form.address = "https://mcp.example.com/mcp"
        form.token = "secret-token"
        XCTAssertTrue(form.canTest)
        XCTAssertFalse(form.canSave, "no test yet")
        await form.test()
        guard case .tools(let tools) = form.visibleOutcome else { return XCTFail("\(form.visibleOutcome)") }
        XCTAssertEqual(tools.map(\.name), ["search", "read"])
        XCTAssertTrue(form.canSave)
        form.address = "https://mcp.example.com/other"
        XCTAssertFalse(form.canSave, "the fields changed after the test")
        XCTAssertEqual(form.visibleOutcome, .untested)
    }

    func testAFailedTestShowsTheErrorAndKeepsSaveOff() async {
        serverFake.failing = true
        let form = form(connections(composio()))
        form.name = "Wiki"; form.auth = .header; form.address = "https://wiki.example.com/mcp"; form.headerName = "X-Api-Key"; form.headerValue = "v"
        await form.test()
        guard case .failed(let message) = form.visibleOutcome else { return XCTFail("\(form.visibleOutcome)") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(form.canSave)
    }

    func testBadFieldsKeepTestOffAndSayWhy() {
        let form = form(connections(composio()))
        form.name = "x"; form.auth = .token; form.address = "http://example.com/mcp"; form.token = "t"
        XCTAssertFalse(form.canTest)
        XCTAssertEqual(form.validationError, "The address must start with https://.")
        form.address = "https://example.com/mcp"; form.token = ""
        XCTAssertEqual(form.validationError, "Enter the token.")
    }

    func testABrowserSignInIsTheTestSoSaveStaysAvailable() {
        let form = form(connections(composio()))
        form.name = "Team"; form.address = "https://mcp.example.com/mcp"
        XCTAssertEqual(form.auth, .oauth)
        XCTAssertFalse(form.testsBeforeSaving)
        XCTAssertFalse(form.canTest)
        XCTAssertTrue(form.canSave)
        XCTAssertEqual(form.saveTitle, "Sign in and save")
    }

    func testALocalCommandShowsTheFullLineAndAsksBeforeItsFirstRun() async {
        let form = form(connections(composio()))
        form.name = "Notes"; form.kind = .command; form.command = "npx"; form.arguments = "-y @example/notes --folder \"My Notes\""
        XCTAssertEqual(form.commandLine, "npx -y @example/notes --folder \"My Notes\"")
        XCTAssertEqual(form.draft.arguments, ["-y", "@example/notes", "--folder", "My Notes"])
        XCTAssertTrue(form.canTest)
        XCTAssertTrue(form.needsConfirmation)
        await form.test()
        XCTAssertEqual(form.visibleOutcome, .untested, "a command that was not agreed to never runs")
        form.confirmCommand()
        XCTAssertFalse(form.needsConfirmation)
        form.arguments += " --verbose"
        XCTAssertTrue(form.needsConfirmation, "a changed command line needs a new agreement")
    }

    func testWhichValuesAreSecret() {
        let form = form(connections(composio()))
        form.kind = .command; form.command = "npx"
        form.environment = [.init(name: "API_TOKEN", value: "v"), .init(name: "", value: "ignored")]
        XCTAssertEqual(form.secretFields, ["environment.API_TOKEN"])
        form.kind = .remote; form.auth = .token
        XCTAssertEqual(form.secretFields, ["token"])
        form.auth = .header
        XCTAssertEqual(form.secretFields, ["headerValue"])
        form.auth = .none
        XCTAssertEqual(form.secretFields, [])
    }

    func testSecretsGoToTheSecretStoreAndNeverToConnectionsJSON() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalogue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("connections.json")
        let connections = connections(composio(), file: file)
        let form = form(connections)
        form.name = "Team docs"; form.auth = .token; form.address = "https://mcp.example.com/mcp"; form.token = "tok-very-secret"
        await form.test()
        let saved = await form.save()
        XCTAssertTrue(saved)
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertTrue(text.contains("Team docs"))
        XCTAssertFalse(text.contains("tok-very-secret"))
        let id = try XCTUnwrap(connections.connections.first?.id)
        XCTAssertEqual(ConnectionSecrets(store: secrets).load(id)?.value, "tok-very-secret")
    }

    func testEditingFillsTheFormAndUpdatesTheConnection() async throws {
        let connections = connections(composio())
        let added = try await connections.addCustom(.init(name: "Team docs", url: URL(string: "https://mcp.example.com/mcp"), auth: .token, token: "t1"))
        let form = CustomServerForm(connections: connections, browser: { self.browser }, editing: added.id)
        XCTAssertEqual(form.name, "Team docs")
        XCTAssertEqual(form.token, "t1")
        XCTAssertEqual(form.title, "Edit custom server")
        form.name = "Docs"
        await form.test()
        let saved = await form.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(connections.connections.map(\.name), ["Docs"])
        XCTAssertEqual(connections.connections.count, 1)
    }

    func testArgumentsSplitLikeAShell() {
        XCTAssertEqual(CustomServerForm.split("a  b"), ["a", "b"])
        XCTAssertEqual(CustomServerForm.split("--path 'my dir' \"x y\" z\\ w"), ["--path", "my dir", "x y", "z w"])
        XCTAssertEqual(CustomServerForm.split(""), [])
        XCTAssertEqual(CustomServerForm.split("\"\""), [""])
    }

    // MARK: S6

    func testACustomRowTurnsOffEditsRemovesAndSaysWhenUnreachable() async throws {
        let connections = connections(composio())
        let added = try await connections.addCustom(.init(name: "Team docs", url: URL(string: "https://mcp.example.com/mcp"), auth: .none))
        var model = ConnectAppsModel(signedIn: false, apps: [], connections: connections.connections, catalog: catalog)
        var row = try XCTUnwrap(model.customRows.first)
        XCTAssertEqual(row.status, "https://mcp.example.com/mcp")
        XCTAssertEqual(row.toggleTitle, "Turn off")

        connections.setEnabled(added.id, false)
        model = ConnectAppsModel(signedIn: false, apps: [], connections: connections.connections, catalog: catalog)
        row = try XCTUnwrap(model.customRows.first)
        XCTAssertEqual(row.toggleTitle, "Turn on")
        XCTAssertEqual(row.status, "Off. https://mcp.example.com/mcp")
        connections.setEnabled(added.id, true)

        serverFake.failing = true
        let problems = await connections.problems()
        XCTAssertEqual(problems.keys.sorted(), [added.id])
        model = ConnectAppsModel(signedIn: true, apps: [], connections: connections.connections, problems: problems, catalog: catalog)
        row = try XCTUnwrap(model.customRows.first)
        XCTAssertTrue(row.status.hasPrefix("Cannot be reached: "), row.status)
        XCTAssertEqual(model.sections.count, 2, "the rest of the screen still works")
        XCTAssertEqual(model.connectedCount, 1)

        await connections.remove(added.id)
        XCTAssertTrue(ConnectAppsModel(signedIn: false, apps: [], connections: connections.connections, catalog: catalog).customRows.isEmpty)
        XCTAssertNil(ConnectionSecrets(store: secrets).load(added.id))
    }

    func testALocalCommandRowShowsItsCommandLineAndIsNotStartedByTheCheck() async throws {
        let connections = connections(composio())
        let added = try await connections.addCustom(.init(name: "Notes", command: "npx", arguments: ["-y", "my server"]))
        let row = try XCTUnwrap(ConnectAppsModel(signedIn: false, apps: [], connections: connections.connections, catalog: catalog).customRows.first)
        XCTAssertTrue(row.isCommand)
        XCTAssertEqual(row.detail, "npx -y \"my server\"")
        let problems = await connections.problems()
        XCTAssertNil(problems[added.id])
    }

    // MARK: S7

    func testDisconnectingADirectAppRemovesItsRow() async throws {
        let composio = composio()
        let connections = connections(composio)
        await flow(composio, connections).start("linear")
        var model = ConnectAppsModel(composio: composio, connections: connections)
        let row = try XCTUnwrap(model.connectedRows.first)
        XCTAssertEqual(row.route, .direct)
        XCTAssertEqual(row.routeLabel, "Direct")
        let id = try XCTUnwrap(row.connectionID)
        XCTAssertNotNil(ConnectionSecrets(store: secrets).load(id))
        await connections.remove(id)
        model = ConnectAppsModel(composio: composio, connections: connections)
        XCTAssertTrue(model.connectedRows.isEmpty)
        XCTAssertNil(ConnectionSecrets(store: secrets).load(id))
        XCTAssertTrue(serverFake.hosts.contains("auth.example.com"))
    }

    // MARK: S8

    func testASignInFromBeforeTheUpdateKeepsItsAppsConnectedThroughComposio() async throws {
        let store = InMemorySecretStore()
        // The credential item as the earlier version wrote it: no account and no renewal fields.
        try store.set(Data(#"{"kind":"signIn","secret":"token","expiresAt":null}"#.utf8), service: ComposioCredentialStore.service, account: ComposioCredentialStore.account)
        let composio = composio(store: ComposioCredentialStore(store: store))
        await composio.loadCredential()
        XCTAssertTrue(composio.isSignedIn)
        composioFake.activate("notion")
        await composio.refreshApps()
        let connections = connections(composio)
        let model = ConnectAppsModel(composio: composio, connections: connections)
        let tile = model.sections.flatMap(\.tiles).first { $0.slug == "notion" }
        XCTAssertEqual(tile?.connected, true)
        XCTAssertEqual(tile?.routeLabel, "Through Composio")
        XCTAssertEqual(model.composioRow?.appNames, ["Notion"])
        let flow = flow(composio, connections)
        await flow.start("notion")
        XCTAssertEqual(flow.state, .connected("notion"), "nothing asks to sign in again")
        XCTAssertTrue(connections.connections.isEmpty)
    }

    // MARK: S9

    func testTheConnectLinkOpensSettingsOnConnectAppsAndStartsTheStep() {
        let url = URL(string: "ironpet://connect/Gmail")!
        XCTAssertEqual(ConnectLink.slug(from: url, catalog: catalog), "gmail")
        XCTAssertEqual(ConnectLink.url(for: "gmail")?.absoluteString, "ironpet://connect/gmail")
        var page: String?
        var started: String?
        XCTAssertTrue(ConnectLink.handle(url, catalog: catalog, openSettings: { page = $0 }, start: { started = $0 }))
        XCTAssertEqual(page, "connections")
        XCTAssertEqual(started, "gmail")
    }

    func testOtherLinksAreNotConnectLinks() {
        for text in ["ironpet://connect/nosuchapp", "ironpet://connect", "ironpet://connect/gmail/extra", "ironpet://connect/gmail?x=1", "ironpet://task_9f3c1e",
                     "ironpet://pair?u=https://x&c=1", "https://connect/gmail"] {
            var called = false
            XCTAssertFalse(ConnectLink.handle(URL(string: text)!, catalog: catalog, openSettings: { _ in called = true }, start: { _ in called = true }), text)
            XCTAssertFalse(called, text)
        }
        XCTAssertNil(RecordLinks.id(from: URL(string: "ironpet://connect/gmail")!))
    }

    // MARK: S10

    func testTheFirstRunTilesNeedNoComposioSignInForADirectApp() async {
        let composio = composio()
        let connections = connections(composio)
        let flow = flow(composio, connections)
        XCTAssertTrue(OnboardingApps.tiles.contains { $0.slug == "notion" })
        XCTAssertEqual(OnboardingAppTiles().tiles.count, 6)
        await flow.start("notion")
        XCTAssertEqual(flow.state, .connected("notion"))
        XCTAssertTrue(composioFake.hosts.isEmpty)
        flow.dismiss()
        await flow.start("gmail")
        XCTAssertEqual(flow.state, .composioStep("gmail"))
        let connected = ConnectAppsModel(composio: composio, connections: connections).connectedSlugs
        let step = OnboardingAppTiles(connected: connected)
        XCTAssertEqual(step.connectedNames, ["Notion"])
        XCTAssertTrue(step.canContinue)
        XCTAssertEqual(step.answer, "Notion")
    }

    // MARK: S11

    func testTheFooterSaysIronPetKeepsTheSignInsAndNoAgentGetsACredential() {
        let text = ConnectAppsModel.footer
        XCTAssertTrue(text.contains("Keychain"))
        XCTAssertTrue(text.contains("forwards your agents' calls"))
        XCTAssertTrue(text.contains("No agent gets a credential"))
        XCTAssertFalse(text.contains("gives it to every agent"))
    }
}
