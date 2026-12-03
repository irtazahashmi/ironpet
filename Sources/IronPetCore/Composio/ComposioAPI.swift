import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Signing in to Composio and the apps connected through it. Settings and the onboarding Apps step read `state` and `apps` and call
/// `signIn`, `signOut`, `saveAPIKey` and `connect`. The agents never call this: they get the Composio MCP server from `mcpServers`,
/// which `ACPBackend` hands to every session.
@MainActor
package final class ComposioAPI: ObservableObject {
    package enum State: Equatable {
        case signedOut
        case signingIn
        /// `account` is the email Composio reported, or "your API key".
        case signedIn(account: String)
    }

    /// Opens `url` in the browser and returns the address the browser was sent back to, with the sign-in code. The Mac adapter listens
    /// on a loopback port; `redirect` is the address it listens on.
    package struct Browser: Sendable {
        package var redirect: @Sendable () async throws -> String
        package var authorize: @Sendable (URL) async throws -> URL

        package init(redirect: @escaping @Sendable () async throws -> String, authorize: @escaping @Sendable (URL) async throws -> URL) {
            self.redirect = redirect
            self.authorize = authorize
        }
    }

    package init(store: ComposioCredentialStore, transport: @escaping ComposioOAuth.Transport, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.transport = transport
        self.now = now
    }

    /// Reads the saved credential on a background thread. The Keychain may ask the user, which must not freeze the pet, so nothing
    /// reads it at launch on the main thread. `renewIfNeeded` waits for this, so an agent never starts before the credential is known.
    package func loadCredential() async {
        if loading == nil {
            let store = store
            loading = Task { [weak self] in
                let loaded = await Task.detached { store.load() }.value
                guard let self, !touched else { return }
                credential = loaded
                state = Self.state(for: loaded)
            }
        }
        await loading?.value
    }

    @Published package private(set) var state: State = .signedOut
    @Published package private(set) var apps: [ComposioApp] = []
    @Published package private(set) var error: String?
    @Published package private(set) var loadingApps = false

    package static let serverName = ComposioApproval.server

    private let store: ComposioCredentialStore
    private let transport: ComposioOAuth.Transport
    private let now: () -> Date
    private var credential: ComposioCredential?
    private var renewal: Task<Bool, Never>?
    private var renewalTimer: Task<Void, Never>?
    /// Counts sign-in attempts, so one the user cancelled finishes without touching the state of the next.
    private var signInAttempt = 0
    private var loading: Task<Void, Never>?
    /// True once a sign-in, a saved key or a sign-out set the credential, so a slower read of the old one is dropped.
    private var touched = false

    package var isSignedIn: Bool { credential != nil }
    package var usesAPIKey: Bool { credential?.kind == .apiKey }
    /// True when IronPet can remove a connection itself. A sign-in credential cannot: Composio documents no remove call for it,
    /// so Settings opens Composio's page instead.
    package var canDisconnectInApp: Bool { usesAPIKey }

    private static func state(for credential: ComposioCredential?) -> State {
        guard let credential else { return .signedOut }
        return .signedIn(account: credential.account ?? (credential.kind == .apiKey ? "your API key" : "your Composio account"))
    }

    // MARK: Sign in and out

    /// The browser flow. Creating an account happens on Composio's page, so a new user needs no other step.
    package func signIn(browser: Browser) async {
        guard state != .signingIn else { return }
        error = nil
        let previous = state
        state = .signingIn
        signInAttempt += 1
        let attempt = signInAttempt
        do {
            let oauth = ComposioOAuth(transport: transport)
            let endpoints = try await oauth.discover()
            guard let registration = endpoints.registration else { throw ComposioOAuth.Failure(message: "Composio's sign-in does not accept new apps.") }
            let redirect = try await browser.redirect()
            let clientID = try await oauth.register(at: registration, redirect: redirect)
            let verifier = ComposioOAuth.verifier()
            let stateValue = ComposioOAuth.verifier()
            let url = oauth.authorizationURL(endpoints: endpoints, clientID: clientID, redirect: redirect,
                                             challenge: ComposioOAuth.challenge(for: verifier), state: stateValue)
            let callback = try await browser.authorize(url)
            guard attempt == signInAttempt else { return }
            let code = try ComposioOAuth.code(from: callback, expectedState: stateValue)
            let tokens = try await oauth.exchange(code: code, verifier: verifier, clientID: clientID, redirect: redirect, endpoints: endpoints, now: now())
            guard attempt == signInAttempt else { return }
            let saved = ComposioCredential(kind: .signIn, secret: tokens.access, refreshToken: tokens.refresh, expiresAt: tokens.expiresAt,
                                           clientID: clientID, tokenEndpoint: endpoints.token)
            guard store.save(saved) else { throw ComposioOAuth.Failure(message: "IronPet could not save the sign-in to the Keychain.") }
            touched = true
            credential = saved
            state = Self.state(for: saved)
            scheduleRenewal()
            await refreshApps()
        } catch {
            guard attempt == signInAttempt else { return }
            self.error = error.localizedDescription
            state = previous == .signingIn ? .signedOut : previous
        }
    }

    /// Gives up a sign-in the user did not finish, for example after closing the browser tab. The state goes back to signed out
    /// with no error, and the abandoned attempt ends without changing anything when its browser wait finally returns.
    package func cancelSignIn() {
        guard state == .signingIn else { return }
        signInAttempt += 1
        error = nil
        state = .signedOut
    }

    /// Uses the user's own Composio API key instead of signing in.
    package func saveAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let saved = ComposioCredential(kind: .apiKey, secret: trimmed)
        guard store.save(saved) else {
            error = "IronPet could not save the API key to the Keychain."
            return
        }
        error = nil
        touched = true
        credential = saved
        state = Self.state(for: saved)
        apps = []
    }

    /// Removes the credential. Agents started after this get no Composio server, and the sessions already running lose it at their
    /// next start, since IronPet never writes the token anywhere else.
    package func signOut() {
        renewalTimer?.cancel()
        renewal?.cancel()
        store.delete()
        touched = true
        credential = nil
        apps = []
        error = nil
        state = .signedOut
    }

    // MARK: Renewal

    /// Renews the access token when it has expired or is about to. Returns false when it needed renewing and could not be.
    /// Waits for a renewal already under way, so two sessions starting together renew once.
    @discardableResult
    package func renewIfNeeded() async -> Bool {
        await loadCredential()
        guard let credential, credential.needsRenewal(now: now()) else { return true }
        if let renewal { return await renewal.value }
        let task = Task { [transport, now] () -> Bool in
            guard let refresh = credential.refreshToken, let clientID = credential.clientID, let endpoint = credential.tokenEndpoint else { return false }
            do {
                let tokens = try await ComposioOAuth(transport: transport).renew(refreshToken: refresh, clientID: clientID, tokenEndpoint: endpoint, now: now())
                var renewed = credential
                renewed.secret = tokens.access
                renewed.refreshToken = tokens.refresh ?? refresh
                renewed.expiresAt = tokens.expiresAt
                guard self.store.save(renewed) else { return false }
                // A sign-out while the request was out wins: it must not bring the credential back.
                guard self.credential != nil else { self.store.delete(); return false }
                self.credential = renewed
                self.error = nil
                return true
            } catch {
                self.error = "Composio sign-in expired. Sign in again."
                return false
            }
        }
        renewal = task
        let ok = await task.value
        renewal = nil
        if ok { scheduleRenewal() }
        return ok
    }

    /// Renews a little before the token expires, so a long-running app never hands an agent an expired one.
    package func scheduleRenewal() {
        renewalTimer?.cancel()
        guard let expiresAt = credential?.expiresAt else { return }
        let wait = max(30, expiresAt.timeIntervalSince(now()) - 300)
        renewalTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.renewIfNeeded()
        }
    }

    // MARK: Agents

    /// The Composio MCP server as an ACP `mcpServers` entry, or nil while signed out. Every chat agent, background job and automation
    /// session takes it from here (`ACPBackend.defaultMCPServers`), so they all have the same tools.
    package var mcpServers: [JSON] {
        guard let credential else { return [] }
        let header: (name: String, value: String) = credential.kind == .apiKey ? ("x-consumer-api-key", credential.secret)
                                                                              : ("Authorization", "Bearer \(credential.secret)")
        return [["type": "http", "name": Self.serverName, "url": ComposioOAuth.mcpURL.absoluteString,
                 "headers": [["name": header.name, "value": header.value]]]]
    }

    // MARK: Apps

    private var client: ComposioMCPClient? {
        guard let credential else { return nil }
        let header = credential.kind == .apiKey ? ["x-consumer-api-key": credential.secret] : ["Authorization": "Bearer \(credential.secret)"]
        return ComposioMCPClient(headers: header, transport: transport)
    }

    /// Reloads the connected apps from Composio.
    package func refreshApps() async {
        guard await renewIfNeeded(), let client else { return }
        loadingApps = true
        defer { loadingApps = false }
        do {
            let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS", ["toolkits": ComposioMCPClient.catalog.map(\.slug), "reinitiate_all": false])
            apps = ComposioMCPClient.apps(in: text, requested: ComposioMCPClient.catalog)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The address where the user approves `app`'s connection. Throws Composio's own error, such as the monthly limit.
    package func connect(_ app: String) async throws -> URL {
        guard await renewIfNeeded(), let client else { throw ComposioOAuth.Failure(message: "Sign in to Composio first.") }
        // The status check already brought back a link for an app that is not connected.
        if let known = apps.first(where: { $0.slug == app.lowercased() })?.connectURL { return known }
        let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS", ["toolkits": [app.lowercased()]])
        guard let link = ComposioConnectLink.find(in: text).first else {
            throw ComposioOAuth.Failure(message: "Composio gave no link to connect \(app).")
        }
        return link.url
    }

    // MARK: Disconnect

    /// Deletes `app`'s connected accounts through Composio's REST API with the user's API key, then reloads the list. Throws when
    /// the credential is a sign-in (no remove call exists for it) or when Composio refuses, and leaves the app connected then.
    package func disconnect(_ app: String) async throws {
        guard let credential, credential.kind == .apiKey else {
            throw ComposioOAuth.Failure(message: "Remove this app on Composio's page.")
        }
        let slug = app.lowercased()
        let rest = ComposioREST(apiKey: credential.secret, transport: transport)
        let accounts = try await rest.activeAccountIDs(toolkit: slug)
        guard !accounts.isEmpty else { throw ComposioOAuth.Failure(message: "Composio shows no connected account for \(app).") }
        do {
            for id in accounts { try await rest.deleteAccount(id: id) }
        } catch {
            // Some accounts may already be gone, so show what Composio has now before reporting the failure.
            await refreshApps()
            throw error
        }
        error = nil
        await refreshApps()
    }
}

/// Composio's REST API (`backend.composio.dev/api/v3`), which takes the project API key in `x-api-key`. The key is never put in an
/// error message.
package struct ComposioREST: Sendable {
    package static let base = URL(string: "https://backend.composio.dev/api/v3")!

    package var apiKey: String
    package var transport: ComposioOAuth.Transport

    /// The ids of the active connected accounts of one toolkit. Composio's reference names the filter `toolkit_slugs` in one place
    /// and `toolkit_slug` in another, so both are sent and the answer is filtered here as well.
    package func activeAccountIDs(toolkit: String) async throws -> [String] {
        var parts = URLComponents(url: Self.base.appendingPathComponent("connected_accounts"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "toolkit_slugs", value: toolkit), URLQueryItem(name: "toolkit_slug", value: toolkit),
                            URLQueryItem(name: "statuses", value: "ACTIVE"), URLQueryItem(name: "limit", value: "50")]
        var request = URLRequest(url: parts.url!)
        request.httpMethod = "GET"
        let (data, status) = try await send(request)
        guard (200..<300).contains(status) else { throw ComposioOAuth.Failure(message: Self.message(status: status, body: data)) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let items = object["items"] as? [[String: Any]] else {
            throw ComposioOAuth.Failure(message: "Composio sent an answer IronPet could not read.")
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String, ((item["toolkit"] as? [String: Any])?["slug"] as? String)?.lowercased() == toolkit else { return nil }
            let state = (item["status"] as? String)?.uppercased()
            return state == nil || state == "ACTIVE" ? id : nil
        }
    }

    package func deleteAccount(id: String) async throws {
        var request = URLRequest(url: Self.base.appendingPathComponent("connected_accounts").appendingPathComponent(id))
        request.httpMethod = "DELETE"
        let (data, status) = try await send(request)
        guard (200..<300).contains(status) else { throw ComposioOAuth.Failure(message: Self.message(status: status, body: data)) }
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        var request = request
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do { return try await transport(request) } catch {
            throw ComposioOAuth.Failure(message: "Could not reach Composio: \(error.localizedDescription)")
        }
    }

    private static func message(status: Int, body: Data) -> String {
        switch status {
        case 401, 403: return "Composio refused this API key. It may lack permission to remove connections."
        case 404: return "Composio no longer has this connection."
        default: return "Composio answered \(status) when removing the connection."
        }
    }
}
