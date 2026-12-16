import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Signing in to Composio and the apps connected through it. Settings and the onboarding Apps step read `state` and `apps` and call
/// `signIn`, `signOut`, `saveAPIKey` and `connect`. The agents never call this: ironpet's own MCP server lists Composio's tools
/// and passes their calls on with the credential held here.
@MainActor
public final class ComposioAccount {
    public enum State: Equatable {
        case signedOut
        case signingIn
        /// `account` is the email Composio reported, or "your API key".
        case signedIn(account: String)
    }

    /// Opens `url` in the browser and returns the address the browser was sent back to, with the sign-in code. The Mac adapter listens
    /// on a loopback port; `redirect` is the address it listens on.
    public struct Browser: Sendable {
        public var redirect: @Sendable () async throws -> String
        public var authorize: @Sendable (URL) async throws -> URL

        public init(redirect: @escaping @Sendable () async throws -> String, authorize: @escaping @Sendable (URL) async throws -> URL) {
            self.redirect = redirect
            self.authorize = authorize
        }
    }

    /// With `deferringLoad` the saved credential is not read here. The Mac app uses that, because the Keychain may ask the user and
    /// `init` runs on the main thread at launch. Call `loadCredential()` instead.
    public init(store: any ComposioCredentialStoring, transport: @escaping ComposioOAuth.Transport, now: @escaping () -> Date = Date.init,
                deferringLoad: Bool = false) {
        self.store = store
        self.transport = transport
        self.now = now
        if !deferringLoad {
            credential = store.load()
            state = Self.state(for: credential)
        }
    }

    /// Reads the saved credential on a background thread, so a Keychain prompt cannot freeze the app. `renewIfNeeded` waits for it,
    /// so an agent never starts before the credential is known.
    public func loadCredential() async {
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

    /// Reads the credential again, off the main thread, after the key it uses was replaced or another was picked.
    public func reloadCredential() async {
        let store = store
        let loaded = await Task.detached { store.load() }.value
        guard loaded != credential else { return }
        touched = true
        credential = loaded
        apps = []
        state = Self.state(for: loaded)
    }

    public private(set) var state: State = .signedOut { didSet { onChange() } }
    public private(set) var apps: [ComposioApp] = [] { didSet { onChange() } }
    public private(set) var error: String? { didSet { onChange() } }
    public private(set) var loadingApps = false { didSet { onChange() } }
    /// Called after any of the four values above changed, so a screen can redraw.
    public var onChange: () -> Void = {}

    public static let serverName = "composio"

    private let store: any ComposioCredentialStoring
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

    public var isSignedIn: Bool { credential != nil }
    public var usesAPIKey: Bool { credential?.kind == .apiKey }
    /// True when IronPet can remove a connection itself. A sign-in credential cannot: Composio documents no remove call for it,
    /// so Settings opens Composio's page instead.
    public var canDisconnectInApp: Bool { usesAPIKey }

    private static func state(for credential: ComposioCredential?) -> State {
        guard let credential else { return .signedOut }
        return .signedIn(account: credential.account ?? (credential.kind == .apiKey ? "your API key" : "your Composio account"))
    }

    // MARK: Sign in and out

    /// The browser flow. Creating an account happens on Composio's page, so a new user needs no other step.
    public func signIn(browser: Browser) async {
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
                                           clientID: clientID, tokenEndpoint: endpoints.token, account: ComposioCredential.email(inToken: tokens.access))
            guard store.save(saved), store.load()?.secret == saved.secret else {
                throw ComposioOAuth.Failure(message: "IronPet could not save the sign-in to the Keychain.")
            }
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
    public func cancelSignIn() {
        guard state == .signingIn else { return }
        signInAttempt += 1
        error = nil
        state = .signedOut
    }

    /// Uses the user's own Composio API key instead of signing in.
    public func saveAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let saved = ComposioCredential(kind: .apiKey, secret: trimmed)
        guard store.save(saved), store.load()?.secret == saved.secret else {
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
    public func signOut() {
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
    public func renewIfNeeded() async -> Bool {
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
    public func scheduleRenewal() {
        renewalTimer?.cancel()
        guard let expiresAt = credential?.expiresAt else { return }
        let wait = max(30, expiresAt.timeIntervalSince(now()) - 300)
        renewalTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.renewIfNeeded()
        }
    }

    /// The credential, for a caller that builds its own connection to Composio.
    public var currentCredential: ComposioCredential? { credential }

    /// The headers that authorize a call to Composio's MCP server, or nil while signed out.
    public var authHeaders: [String: String]? {
        guard let credential else { return nil }
        return credential.kind == .apiKey ? ["x-consumer-api-key": credential.secret] : ["Authorization": "Bearer \(credential.secret)"]
    }

    // MARK: Apps

    public var client: ComposioMCPClient? {
        authHeaders.map { ComposioMCPClient(headers: $0, transport: transport) }
    }

    /// Reloads the connected apps from Composio.
    public func refreshApps() async {
        guard await renewIfNeeded(), let client else { return }
        loadingApps = true
        defer { loadingApps = false }
        do {
            let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS", ["action": "list", "toolkits": ComposioMCPClient.catalog.map(\.slug)])
            let found = try ComposioMCPClient.connections(in: text, requested: ComposioMCPClient.catalog)
            apps = found.apps
            error = nil
            adoptAccount(found.account ?? ComposioCredential.email(inToken: credential?.secret ?? ""))
        } catch {
            // A list from before the failure may be stale, and an empty list reads as "could not load" in Settings.
            apps = []
            self.error = error.localizedDescription
        }
    }

    /// Keeps the account label Composio reported, when the credential has none yet.
    private func adoptAccount(_ label: String?) {
        guard var current = credential, current.account == nil, let label, !label.isEmpty else { return }
        current.account = label
        guard store.save(current) else { return }
        credential = current
        state = Self.state(for: current)
    }

    /// The address where the user approves `app`'s connection. Throws Composio's own error, such as the monthly limit.
    public func connect(_ app: String) async throws -> URL {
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
    public func disconnect(_ app: String) async throws {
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
public struct ComposioREST: Sendable {
    public init(apiKey: String, transport: @escaping ComposioOAuth.Transport) { self.apiKey = apiKey; self.transport = transport }

    public static let base = URL(string: "https://backend.composio.dev/api/v3")!

    public var apiKey: String
    public var transport: ComposioOAuth.Transport

    /// The ids of the active connected accounts of one toolkit. Composio's reference names the filter `toolkit_slugs` in one place
    /// and `toolkit_slug` in another, so both are sent and the answer is filtered here as well.
    public func activeAccountIDs(toolkit: String) async throws -> [String] {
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

    public func deleteAccount(id: String) async throws {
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
