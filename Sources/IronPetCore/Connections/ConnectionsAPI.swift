import Foundation
#if canImport(Combine)
import Combine
#endif
import IronPetKit

/// The apps the user connected straight to an MCP server: a direct app's official server with a browser sign-in, a custom URL with a
/// sign-in, a token, a header or nothing, and a custom local command. Records are in `connections.json`, secrets in the secret store.
/// Composio's own sign-in stays in `ComposioAPI`. Only the user adds or changes a connection: no agent tool and no remote route calls
/// `connectDirect`, `addCustom`, `update` or `remove`.
@MainActor
package final class ConnectionsAPI: ObservableObject {
    package typealias Browser = ComposioAccount.Browser
    package typealias Transport = MCPHTTPClient.Transport

    package struct Failure: LocalizedError, Equatable {
        package var message: String
        /// The HTTP status of a refused request, when there was one.
        package var status: Int?
        package init(message: String, status: Int? = nil) { self.message = message; self.status = status }
        package var errorDescription: String? { message }
    }

    /// What the user typed into the custom server form, before it becomes a `Connection`.
    package struct Draft: Sendable {
        package var name: String
        package var url: URL?
        package var command: String?
        package var arguments: [String]
        package var auth: Connection.Auth
        /// The bearer token for `.token`.
        package var token: String?
        package var headerName: String?
        package var headerValue: String?
        package var environment: [String: String]

        package init(name: String, url: URL? = nil, command: String? = nil, arguments: [String] = [], auth: Connection.Auth = .none,
                     token: String? = nil, headerName: String? = nil, headerValue: String? = nil, environment: [String: String] = [:]) {
            self.name = name
            self.url = url
            self.command = command
            self.arguments = arguments
            self.auth = auth
            self.token = token
            self.headerName = headerName
            self.headerValue = headerValue
            self.environment = environment
        }
    }

    @Published package private(set) var connections: [Connection] = []

    private let store: ConnectionStore
    private let secrets: ConnectionSecrets
    private let transport: Transport
    private let spawner: ProcessSpawner
    private let now: () -> Date
    private let catalog: ComposioCatalog
    private let composio: ComposioAPI?
    private var toolCache: [String: [MCPTool]] = [:]
    private var renewals: [String: Task<Bool, Never>] = [:]
    private var stdio: [String: MCPStdioClient] = [:]

    package init(store: ConnectionStore = ConnectionStore(), secrets: ConnectionSecrets, transport: @escaping Transport = MCPHTTPClient.urlSession,
                 spawner: ProcessSpawner = POSIXProcessSpawner(), now: @escaping () -> Date = Date.init, catalog: ComposioCatalog = .shared,
                 composio: ComposioAPI? = nil) {
        self.store = store
        self.secrets = secrets
        self.transport = transport
        self.spawner = spawner
        self.now = now
        self.catalog = catalog
        self.composio = composio
        connections = store.load()
    }

    package func connection(_ id: String) -> Connection? { connections.first { $0.id == id } }

    // MARK: Routes

    /// How an app is reached. The catalogue says `direct` for some apps, but an app Composio already reports as connected stays on
    /// Composio unless the user also connected it directly, so an update never drops a working connection.
    package func effectiveRoute(of slug: String) -> Connection.Route {
        Self.effectiveRoute(entry: catalog.entry(slug), hasDirectConnection: directConnection(for: slug) != nil,
                            composioConnected: composio?.apps.first { $0.slug == slug.lowercased() }?.connected ?? false)
    }

    package static func effectiveRoute(entry: ComposioCatalog.Entry?, hasDirectConnection: Bool, composioConnected: Bool) -> Connection.Route {
        ConnectRoute.effective(entry: entry, hasDirectConnection: hasDirectConnection, composioConnected: composioConnected)
    }

    /// The direct connection that serves `slug`. Jira and Confluence name the same server, so one connection serves both.
    package func directConnection(for slug: String) -> Connection? {
        let url = catalog.entry(slug)?.url
        return connections.first { $0.route == .direct && ($0.app == slug.lowercased() || (url != nil && $0.url == url)) }
    }

    // MARK: Connect

    /// Signs in to a direct app's official server in the browser and records the connection.
    @discardableResult
    package func connectDirect(app slug: String, browser: Browser) async throws -> Connection {
        guard let entry = catalog.entry(slug), entry.route == .direct, let url = entry.url else {
            throw Failure(message: "\(catalog.name(of: slug)) has no direct connection.")
        }
        if let existing = directConnection(for: slug) { return existing }
        let connection = Connection(app: entry.slug, name: entry.name, route: .direct, url: url, auth: .oauth)
        return try await signIn(connection, browser: browser)
    }

    /// Adds a custom server. For `.oauth` the browser sign-in runs first; the other kinds are recorded as given. The connection is saved
    /// only when its secret was saved. A local command is recorded and not started.
    @discardableResult
    package func addCustom(_ draft: Draft, browser: Browser? = nil) async throws -> Connection {
        try Self.validate(draft)
        let connection = Connection(name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), route: .custom,
                                    url: draft.command == nil ? draft.url : nil, command: draft.command, arguments: draft.arguments,
                                    environmentNames: draft.environment.keys.sorted(), auth: draft.command == nil ? draft.auth : .none,
                                    headerName: draft.auth == .header ? draft.headerName : nil)
        if connection.auth == .oauth {
            guard let browser else { throw Failure(message: "Signing in needs a browser.") }
            return try await signIn(connection, browser: browser)
        }
        let secret = ConnectionSecret(value: connection.auth == .token ? draft.token : draft.headerValue, environment: draft.environment)
        try save(connection, secret: secret)
        return connection
    }

    private func signIn(_ connection: Connection, browser: Browser) async throws -> Connection {
        guard let url = connection.url else { throw Failure(message: "The server has no address.") }
        let oauth = MCPOAuth(resource: url, name: connection.name, transport: transport)
        do {
            let endpoints = try await oauth.discover()
            guard let registration = endpoints.registration else { throw MCPOAuth.Failure(message: "\(connection.name)'s sign-in does not accept new apps.") }
            let redirect = try await browser.redirect()
            let clientID = try await oauth.register(at: registration, redirect: redirect)
            let verifier = MCPOAuth.verifier()
            let state = MCPOAuth.verifier()
            let authorize = oauth.authorizationURL(endpoints: endpoints, clientID: clientID, redirect: redirect,
                                                   challenge: MCPOAuth.challenge(for: verifier), state: state)
            let callback = try await browser.authorize(authorize)
            let code = try MCPOAuth.code(from: callback, expectedState: state, name: connection.name)
            let tokens = try await oauth.exchange(code: code, verifier: verifier, clientID: clientID, redirect: redirect, endpoints: endpoints, now: now())
            let secret = ConnectionSecret(accessToken: tokens.access, refreshToken: tokens.refresh, expiresAt: tokens.expiresAt, clientID: clientID,
                                          tokenEndpoint: endpoints.token, revocationEndpoint: endpoints.revocation)
            try save(connection, secret: secret)
            return connection
        } catch let failure as MCPOAuth.Failure {
            throw Failure(message: failure.message)
        }
    }

    private func save(_ connection: Connection, secret: ConnectionSecret) throws {
        // `--test-mode` reads no secret, so a saved one cannot be checked there.
        guard secrets.save(secret, for: connection.id), CommandLine.arguments.contains("--test-mode") || secrets.load(connection.id) != nil else {
            throw Failure(message: "IronPet could not save the connection's secret to the Keychain.")
        }
        var list = connections
        list.removeAll { $0.id == connection.id }
        list.append(connection)
        guard store.save(list) else {
            secrets.delete(connection.id)
            throw Failure(message: "IronPet could not save the connection.")
        }
        connections = list
    }

    nonisolated static func validate(_ draft: Draft) throws {
        guard !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(message: "Give the server a name.") }
        if let command = draft.command {
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(message: "Enter the command to run.") }
            return
        }
        guard let url = draft.url, let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
            throw Failure(message: "Enter the server's address, such as https://example.com/mcp.")
        }
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else { throw Failure(message: "The address must start with https://.") }
        if draft.auth == .token, (draft.token ?? "").isEmpty { throw Failure(message: "Enter the token.") }
        let lineBreaks = CharacterSet(charactersIn: "\r\n")
        if [draft.token, draft.headerValue].contains(where: { $0?.rangeOfCharacter(from: lineBreaks) != nil }) {
            throw Failure(message: "The token and header value must be on one line.")
        }
        if draft.auth == .header {
            let name = draft.headerName ?? ""
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value != 58 && $0.value != 127 }) else {
                throw Failure(message: "Enter a header name such as X-Api-Key.")
            }
            if (draft.headerValue ?? "").isEmpty { throw Failure(message: "Enter the header value.") }
        }
    }

    /// The fields of a custom connection as the edit form shows them, secrets included. The values come from the secret store and go
    /// nowhere else. Nil for a connection that is not custom.
    package func editableDraft(_ id: String) -> Draft? {
        guard let connection = connection(id), connection.route == .custom else { return nil }
        let secret = secrets.load(id)
        return Draft(name: connection.name, url: connection.url, command: connection.command, arguments: connection.arguments, auth: connection.auth,
                     token: connection.auth == .token ? secret?.value : nil, headerName: connection.headerName,
                     headerValue: connection.auth == .header ? secret?.value : nil,
                     environment: secret?.environment ?? Dictionary(uniqueKeysWithValues: connection.environmentNames.map { ($0, "") }))
    }

    /// Checks every turned-on custom server with an address and returns why each one that failed cannot be reached, by connection id.
    /// A local command is not started, since it runs only after the user agreed. A failure of one server does not stop the others.
    package func problems() async -> [String: String] {
        var found: [String: String] = [:]
        for connection in connections where connection.route == .custom && connection.enabled && connection.command == nil {
            do { _ = try await tools(of: connection.id, refresh: true) } catch { found[connection.id] = error.localizedDescription }
        }
        return found
    }

    // MARK: Test

    /// Connects to a server that is not saved yet and returns its tools. A local command runs only with `confirmed: true`, which the
    /// caller passes after the user agreed to run it. Throws a message that names what failed.
    package func test(_ draft: Draft, confirmed: Bool) async throws -> [MCPTool] {
        try Self.validate(draft)
        if let command = draft.command {
            guard confirmed else { throw Failure(message: "Confirm before IronPet runs \(command).") }
            let client = MCPStdioClient(command: command, arguments: draft.arguments, environment: draft.environment, spawner: spawner)
            defer { client.close() }
            return try await run { try await client.listTools() }
        }
        guard let url = draft.url else { throw Failure(message: "Enter the server's address.") }
        var headers: [String: String] = [:]
        switch draft.auth {
        case .token: headers["Authorization"] = "Bearer \(draft.token ?? "")"
        case .header: headers[draft.headerName ?? ""] = draft.headerValue ?? ""
        case .oauth: throw Failure(message: "Sign in to test this server.")
        case .none: break
        }
        let client = MCPHTTPClient(url: url, name: draft.name, headers: headers, transport: transport)
        return try await run { try await client.listTools() }
    }

    private func run<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let failure as MCPHTTPClient.Failure { throw Failure(message: failure.message, status: failure.status) }
        catch let failure as MCPStdioClient.Failure { throw Failure(message: failure.message) }
    }

    // MARK: Tools

    /// The tools of a connection. Renews an expired sign-in first. A saved list is returned unless `refresh` is true. A local command
    /// runs only with `confirmed: true`.
    package func tools(of id: String, refresh: Bool = false, confirmed: Bool = false) async throws -> [MCPTool] {
        guard let connection = connection(id) else { throw Failure(message: "That connection no longer exists.") }
        if !refresh, let cached = toolCache[id] { return cached }
        let tools = try await withClient(connection, confirmed: confirmed) { try await $0.listTools() }
        toolCache[id] = tools
        return tools
    }

    /// Calls one tool of a connection. Callers check the user's approval first.
    package func call(_ tool: String, _ arguments: [String: Any], on id: String, confirmed: Bool = false) async throws -> MCPToolResult {
        guard let connection = connection(id) else { throw Failure(message: "That connection no longer exists.") }
        guard connection.enabled else { throw Failure(message: "\(connection.name) is turned off.") }
        return try await withClient(connection, confirmed: confirmed) { try await $0.callTool(tool, arguments) }
    }

    private protocol Client {
        func listTools() async throws -> [MCPTool]
        func callTool(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult
    }
    private struct HTTPClient: Client {
        var client: MCPHTTPClient
        func listTools() async throws -> [MCPTool] { try await client.listTools() }
        func callTool(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult { try await client.callTool(tool, arguments) }
    }
    private struct StdioClient: Client {
        var client: MCPStdioClient
        func listTools() async throws -> [MCPTool] { try await client.listTools() }
        func callTool(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult { try await client.callTool(tool, arguments) }
    }

    private func withClient<T>(_ connection: Connection, confirmed: Bool, _ work: (Client) async throws -> T) async throws -> T {
        if let command = connection.command {
            guard confirmed else { throw Failure(message: "Confirm before IronPet runs \(command).") }
            let client: MCPStdioClient
            if let running = stdio[connection.id] {
                client = running
            } else {
                let environment = secrets.load(connection.id)?.environment ?? [:]
                let id = connection.id
                client = MCPStdioClient(command: command, arguments: connection.arguments, environment: environment, spawner: spawner,
                                        onToolsChanged: { [weak self] in Task { @MainActor in self?.toolCache[id] = nil } })
                stdio[connection.id] = client
            }
            do {
                return try await run { try await work(StdioClient(client: client)) }
            } catch {
                if !client.isUsable {
                    client.close()
                    stdio[connection.id] = nil
                }
                throw error
            }
        }
        guard let url = connection.url else { throw Failure(message: "\(connection.name) has no address.") }
        if connection.auth == .oauth { _ = await renewIfNeeded(connection.id) }
        do {
            return try await run { try await work(HTTPClient(client: httpClient(for: connection, url: url))) }
        } catch let failure as Failure where failure.status == 401 && connection.auth == .oauth {
            // The server refused a token the clock says is fresh. Renew once and try again.
            guard await renewIfNeeded(connection.id, force: true) else { throw Failure(message: "\(connection.name) no longer accepts this sign-in. Sign in again.") }
            return try await run { try await work(HTTPClient(client: httpClient(for: connection, url: url))) }
        }
    }

    private func httpClient(for connection: Connection, url: URL) -> MCPHTTPClient {
        let secret = secrets.load(connection.id)
        var headers: [String: String] = [:]
        switch connection.auth {
        case .oauth: if let token = secret?.accessToken { headers["Authorization"] = "Bearer \(token)" }
        case .token: if let token = secret?.value { headers["Authorization"] = "Bearer \(token)" }
        case .header: if let name = connection.headerName, let value = secret?.value { headers[name] = value }
        case .none: break
        }
        return MCPHTTPClient(url: url, name: connection.name, headers: headers, transport: transport)
    }

    // MARK: Renewal

    /// Renews the access token of a sign-in when it has expired or is about to. Returns false when it needed renewing and could not be.
    /// Callers that arrive while a renewal runs wait for it, so two calls renew once.
    @discardableResult
    package func renewIfNeeded(_ id: String, force: Bool = false) async -> Bool {
        guard let connection = connection(id), connection.auth == .oauth, let url = connection.url, let secret = secrets.load(id) else { return true }
        guard force || secret.needsRenewal(now: now()) else { return true }
        if let running = renewals[id] { return await running.value }
        let task = Task { [secrets, transport, now] () -> Bool in
            guard let refresh = secret.refreshToken, let clientID = secret.clientID, let endpoint = secret.tokenEndpoint else { return false }
            do {
                let tokens = try await MCPOAuth(resource: url, name: connection.name, transport: transport)
                    .renew(refreshToken: refresh, clientID: clientID, tokenEndpoint: endpoint, now: now())
                var renewed = secret
                renewed.accessToken = tokens.access
                renewed.refreshToken = tokens.refresh ?? refresh
                renewed.expiresAt = tokens.expiresAt
                return secrets.save(renewed, for: id)
            } catch {
                return false
            }
        }
        renewals[id] = task
        let renewed = await task.value
        renewals[id] = nil
        return renewed
    }

    // MARK: Change and remove

    package func setEnabled(_ id: String, _ enabled: Bool) {
        change(id) { $0.enabled = enabled }
    }

    package func rename(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        change(id) { $0.name = trimmed }
    }

    /// Adds `tool` to the tools the user chose to run without asking.
    package func allow(_ tool: String, in id: String) {
        change(id) { if !$0.allowedTools.contains(tool) { $0.allowedTools.append(tool) } }
    }

    package func disallow(_ tool: String, in id: String) {
        change(id) { $0.allowedTools.removeAll { $0 == tool } }
    }

    /// Replaces a custom connection's fields and its secret. A sign-in connection keeps its tokens.
    package func update(_ id: String, with draft: Draft) throws {
        guard let existing = connection(id), existing.route == .custom else { throw Failure(message: "That connection cannot be edited.") }
        try Self.validate(draft)
        var changed = existing
        changed.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        changed.url = draft.command == nil ? draft.url : nil
        changed.command = draft.command
        changed.arguments = draft.arguments
        changed.environmentNames = draft.environment.keys.sorted()
        changed.auth = draft.command == nil ? draft.auth : .none
        changed.headerName = draft.auth == .header ? draft.headerName : nil
        changed.deviceLocal = draft.command != nil
        var secret = secrets.load(id) ?? ConnectionSecret()
        if existing.url != changed.url || existing.auth != changed.auth {
            // A sign-in belongs to one server. Keep none of it for another address or another way to sign in.
            secret = ConnectionSecret(value: secret.value, environment: secret.environment)
        }
        if changed.auth == .token { secret.value = draft.token } else if changed.auth == .header { secret.value = draft.headerValue }
        secret.environment = draft.environment
        try save(changed, secret: secret)
        toolCache[id] = nil
        stdio.removeValue(forKey: id)?.close()
    }

    private func change(_ id: String, _ edit: (inout Connection) -> Void) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        var list = connections
        edit(&list[index])
        guard store.save(list) else { return }
        connections = list
    }

    /// Disconnects: revokes the sign-in when the server's metadata named a revocation endpoint, then deletes the secret and the record.
    /// A missing endpoint or a revocation that fails still deletes both.
    package func remove(_ id: String) async {
        guard let connection = connection(id) else { return }
        if connection.auth == .oauth, let url = connection.url, let secret = secrets.load(id),
           let endpoint = secret.revocationEndpoint, let clientID = secret.clientID, let token = secret.refreshToken ?? secret.accessToken {
            let oauth = MCPOAuth(resource: url, name: connection.name, transport: transport)
            try? await oauth.revoke(token: token, clientID: clientID, endpoint: endpoint, isRefreshToken: secret.refreshToken != nil)
        }
        stdio.removeValue(forKey: id)?.close()
        secrets.delete(id)
        var list = connections
        list.removeAll { $0.id == id }
        if store.save(list) { connections = list }
        toolCache[id] = nil
        renewals[id]?.cancel()
        renewals[id] = nil
    }
}
