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
    /// True when IronPet can remove a connection itself. The remove action of `COMPOSIO_MANAGE_CONNECTIONS` works for a sign-in and
    /// for an API key, so this holds whenever signed in. When a remove fails, Settings opens Composio's page instead.
    public var canDisconnectInApp: Bool { isSignedIn }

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

    /// Reloads the connected apps from Composio. `requested` is the apps to ask about, since the tool has no "list all". The default
    /// is the twelve apps the iPhone shows.
    public func refreshApps(requested: [(slug: String, name: String)] = ComposioMCPClient.catalog) async {
        guard await renewIfNeeded(), let client else { return }
        loadingApps = true
        defer { loadingApps = false }
        do {
            let found = try await list(requested, with: client)
            apps = found.apps
            error = nil
            adoptAccount(found.account ?? ComposioCredential.email(inToken: credential?.secret ?? ""))
        } catch {
            // A list from before the failure may be stale, and an empty list reads as "could not load" in Settings.
            apps = []
            self.error = error.localizedDescription
        }
    }

    /// Asks about `requested` with the list action, which never starts a connection.
    private func list(_ requested: [(slug: String, name: String)], with client: ComposioMCPClient) async throws -> ComposioMCPClient.Connections {
        let slugs = requested.map(\.slug)
        let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS", ["toolkits": ComposioMCPClient.toolkits(slugs, action: "list")])
        return try ComposioMCPClient.connections(in: text, requested: requested)
    }

    /// Checks one app and puts its row in `apps`, adding it when the list did not have it. Returns the row. A failure keeps the
    /// rows as they were and is reported in `error`.
    @discardableResult
    public func recheck(_ app: String, name: String? = nil) async -> ComposioApp? {
        guard await renewIfNeeded(), let client else { return nil }
        let slug = app.lowercased()
        let label = name ?? apps.first { $0.slug == slug }?.name ?? slug
        do {
            guard let row = try await list([(slug, label)], with: client).apps.first else { return nil }
            if let index = apps.firstIndex(where: { $0.slug == slug }) { apps[index] = row } else { apps.append(row) }
            return row
        } catch {
            self.error = error.localizedDescription
            return nil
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

    /// What pressing Connect did.
    public enum ConnectResult: Equatable, Sendable {
        /// Composio already has an active account for the app. Nothing was opened.
        case connected
        /// The page where the user approves the connection.
        case link(URL)
    }

    /// Connects `app`. It lists the app first and, when an account is active, marks it connected and returns `.connected`. Otherwise it
    /// asks Composio to add the app and returns the link. Throws Composio's own error, such as the monthly limit.
    public func connect(_ app: String, name: String? = nil) async throws -> ConnectResult {
        guard await renewIfNeeded(), let client else { throw ComposioOAuth.Failure(message: "Sign in to Composio first.") }
        let slug = app.lowercased()
        if let row = await recheck(slug, name: name), row.connected { return .connected }
        // A list answer carries no link, so a new one is asked for here, for this app only.
        let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS", ["toolkits": ComposioMCPClient.toolkits([slug], action: "add")])
        guard let link = ComposioConnectLink.find(in: text).first else {
            throw ComposioOAuth.Failure(message: "Composio gave no link to connect \(app).")
        }
        return .link(link.url)
    }

    /// Checks `app` every `interval` until it is connected, for at most `timeout`. Returns whether it became connected. The user
    /// approves in the browser, so this is what makes the row change without a restart. Coming back to the app checks too.
    @discardableResult
    public func watchConnection(_ app: String, every interval: Duration = .seconds(3), for timeout: Duration = .seconds(180)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return false }
            if let row = await recheck(app), row.connected { return true }
        }
        return false
    }

    // MARK: Disconnect

    /// Removes every active account of `app`: it lists the app, removes each `account_id`, and lists again. Throws when Composio refuses
    /// a remove or still shows the app connected afterwards, and the row then shows what Composio reports.
    public func disconnect(_ app: String, name: String? = nil) async throws {
        guard await renewIfNeeded(), let client else { throw ComposioOAuth.Failure(message: "Sign in to Composio first.") }
        let slug = app.lowercased()
        guard let before = await recheck(slug, name: name) else { throw ComposioOAuth.Failure(message: error ?? "Composio could not be reached.") }
        guard before.connected else { return }
        do {
            for account in before.accounts {
                let text = try await client.call("COMPOSIO_MANAGE_CONNECTIONS",
                                                 ["toolkits": ComposioMCPClient.toolkits([slug], action: "remove", accountID: account.id)])
                if let failure = ComposioMCPClient.failure(in: text) { throw ComposioOAuth.Failure(message: failure) }
            }
        } catch {
            // Some accounts may already be gone, so show what Composio has now before reporting the failure.
            await recheck(slug)
            throw error
        }
        error = nil
        let after = await recheck(slug)
        if after?.connected == true { throw ComposioOAuth.Failure(message: "Composio still shows \(before.name) as connected.") }
    }
}
