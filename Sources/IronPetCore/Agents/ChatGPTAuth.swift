#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Combine)
import Combine
#endif
import IronPetKit

/// How the built-in agent authenticates when OpenAI is the chosen model provider.
package enum BuiltinOpenAIAuth: String, CaseIterable, Identifiable, Sendable {
    case apiKey = "apiKey"
    case chatGPT = "chatgpt"

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .apiKey: return "Paste API key"
        case .chatGPT: return "Sign in with ChatGPT"
        }
    }

    package static let defaultMethod = BuiltinOpenAIAuth.apiKey

    package static func resolve(_ raw: String?) -> BuiltinOpenAIAuth {
        raw.flatMap(Self.init(rawValue:)) ?? defaultMethod
    }
}

/// OAuth tokens from "Sign in with ChatGPT" for the built-in agent. Kept only in the secret store (Keychain on macOS),
/// never written to `~/.ironpet`, `config.json`, `auth.json`, or logs.
package struct ChatGPTCredential: Codable, Equatable, Sendable {
    package var accessToken: String
    package var refreshToken: String
    package var expiresAt: Date
    /// The ChatGPT account/workspace id from the JWT `https://api.openai.com/auth` claim, used by OpenAI's Codex backend.
    package var accountId: String?
    /// Email or display name from the ID or access token, shown in Settings and Onboarding.
    package var account: String?

    package init(accessToken: String, refreshToken: String, expiresAt: Date, accountId: String? = nil, account: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountId = accountId
        self.account = account
    }

    /// True when the access token has expired or will expire within `leeway` seconds.
    package func needsRenewal(now: Date = Date(), leeway: TimeInterval = 300) -> Bool {
        expiresAt.timeIntervalSince(now) < leeway
    }

    /// True when the access token is already past its expiry time.
    package func isExpired(now: Date = Date()) -> Bool {
        expiresAt <= now
    }

    /// Reads the `chatgpt_account_id` claim from an OpenAI JWT without verifying the signature.
    package static func extractAccountId(from token: String) -> String? {
        guard let claims = jwtPayload(token),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let id = auth["chatgpt_account_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Reads the user's email or display name from an OpenAI ID or access token JWT.
    package static func extractEmail(from token: String) -> String? {
        guard let claims = jwtPayload(token) else { return nil }
        if let profile = claims["https://api.openai.com/profile"] as? [String: Any],
           let email = profile["email"] as? String, !email.isEmpty {
            return email
        }
        return ["email", "preferred_username", "name"]
            .compactMap { claims[$0] as? String }
            .first { !$0.isEmpty }
    }

    private static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return claims
    }
}

/// Keychain-backed persistence for the ChatGPT OAuth credential under service `ironpet.builtin-agent`, account `openai-chatgpt`.
package struct ChatGPTCredentialStore: Sendable {
    package static let service = BuiltinAgentKeys.service
    package static let account = "openai-chatgpt"

    package var store: SecretStore

    package init(store: SecretStore) { self.store = store }

    package static var unsupported: ChatGPTCredentialStore { ChatGPTCredentialStore(store: UnsupportedSecretStore()) }

    package func load() -> ChatGPTCredential? {
        guard let data = try? store.get(service: Self.service, account: Self.account) else { return nil }
        return try? JSONDecoder().decode(ChatGPTCredential.self, from: data)
    }

    @discardableResult
    package func save(_ credential: ChatGPTCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        return (try? store.set(data, service: Self.service, account: Self.account)) != nil
    }

    package func delete() {
        try? store.delete(service: Self.service, account: Self.account)
    }
}

/// OpenAI's browser OAuth 2.0 + PKCE flow for Sign in with ChatGPT (Plus/Pro subscription).
/// IronPet is a public PKCE client with a loopback redirect (`http://localhost:1455/auth/callback`) and holds no client secret.
/// Every network call goes through `transport` so tests can drive the full flow without the network.
package struct ChatGPTOAuth: Sendable {
    package typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    package struct Failure: LocalizedError, Equatable {
        package var message: String
        /// True when OpenAI explicitly rejected the token or grant (400/401, `invalid_grant`, etc.), meaning the user must sign in again.
        package var isAuthRejected: Bool

        package init(message: String, isAuthRejected: Bool = false) {
            self.message = message
            self.isAuthRejected = isAuthRejected
        }

        package var errorDescription: String? { message }
    }

    package static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    package static let authorizeURL = URL(string: "https://auth.openai.com/oauth/authorize")!
    package static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    package static let redirectPort: UInt16 = 1455
    package static let callbackPath = "/auth/callback"
    package static let redirectURI = "http://localhost:\(redirectPort)\(callbackPath)"
    package static let scope = "openid profile email offline_access"
    package static let originator = "pi"

    package var transport: Transport

    package init(transport: @escaping Transport = ChatGPTOAuth.defaultTransport) {
        self.transport = transport
    }

    package static let defaultTransport: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    // MARK: PKCE

    package static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return base64URL(Data(bytes))
    }

    package static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    package static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Authorization URL & callback

    package func authorizationURL(redirect: String = ChatGPTOAuth.redirectURI, challenge: String, state: String) -> URL {
        var parts = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: Self.originator),
        ]
        return parts.url!
    }

    /// Extracts the authorization code from the loopback callback URL after verifying `state`.
    package static func code(from callback: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            let detail = value("error_description") ?? "ChatGPT sign-in failed: \(error)"
            throw Failure(message: detail)
        }
        guard value("state") == expectedState else {
            throw Failure(message: "The sign-in answer did not match the request. Try again.")
        }
        guard let code = value("code"), !code.isEmpty else {
            throw Failure(message: "OpenAI sent no sign-in code.")
        }
        return code
    }

    // MARK: Token exchange & refresh

    package func exchange(code: String, verifier: String, redirect: String = ChatGPTOAuth.redirectURI, now: Date = Date()) async throws -> ChatGPTCredential {
        try await requestTokens(
            form: [
                "grant_type": "authorization_code",
                "client_id": Self.clientID,
                "code": code,
                "code_verifier": verifier,
                "redirect_uri": redirect,
            ],
            fallbackRefreshToken: nil,
            fallbackAccount: nil,
            now: now
        )
    }

    package func renew(refreshToken: String, previousAccount: String? = nil, now: Date = Date()) async throws -> ChatGPTCredential {
        try await requestTokens(
            form: [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": Self.clientID,
            ],
            fallbackRefreshToken: refreshToken,
            fallbackAccount: previousAccount,
            now: now
        )
    }

    private func requestTokens(form: [String: String], fallbackRefreshToken: String?, fallbackAccount: String?, now: Date) async throws -> ChatGPTCredential {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=")
        request.httpBody = Data(form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&").utf8)

        let data: Data
        let status: Int
        do {
            (data, status) = try await transport(request)
        } catch {
            throw Failure(message: "Could not reach OpenAI to sign in: \(error.localizedDescription)", isAuthRejected: false)
        }

        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let object else {
            let code = (object?["error"] as? String) ?? ((object?["error"] as? [String: Any])?["code"] as? String)
            let detail = (object?["error_description"] as? String)
                ?? ((object?["error"] as? [String: Any])?["message"] as? String)
                ?? code
            let rejected = status == 400 || status == 401 || status == 403
                || code == "invalid_grant" || code == "refresh_token_reused" || code == "invalid_token"
            let message = rejected
                ? "Your ChatGPT sign-in expired or was rejected. Sign in again."
                : "OpenAI answered \(status)" + (detail.map { ": \($0)" } ?? ".")
            throw Failure(message: message, isAuthRejected: rejected)
        }

        guard let access = object["access_token"] as? String, !access.isEmpty else {
            throw Failure(message: "OpenAI sent no access token.")
        }
        guard let refresh = (object["refresh_token"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? fallbackRefreshToken else {
            throw Failure(message: "OpenAI sent no refresh token.")
        }
        let lifetime = (object["expires_in"] as? Double)
            ?? (object["expires_in"] as? Int).map(Double.init)
            ?? 3600
        let idToken = object["id_token"] as? String
        let accountId = ChatGPTCredential.extractAccountId(from: access)
        let account = idToken.flatMap(ChatGPTCredential.extractEmail(from:))
            ?? ChatGPTCredential.extractEmail(from: access)
            ?? fallbackAccount
        return ChatGPTCredential(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: now.addingTimeInterval(lifetime),
            accountId: accountId,
            account: account
        )
    }
}

/// Manages the user's ChatGPT OAuth sign-in for the built-in agent: browser login, Keychain persistence,
/// proactive and on-demand token refresh, and signed-in / expired state for Onboarding, Settings, and Chat.
@MainActor
package final class ChatGPTAccount {
    package enum State: Equatable {
        case signedOut
        case signingIn
        case signedIn(account: String)
        case expired(account: String?)
    }

    package struct Browser: Sendable {
        package var redirect: @Sendable () async throws -> String
        package var authorize: @Sendable (URL) async throws -> URL

        package init(redirect: @escaping @Sendable () async throws -> String, authorize: @escaping @Sendable (URL) async throws -> URL) {
            self.redirect = redirect
            self.authorize = authorize
        }
    }

    /// The shared account used by Onboarding, Settings, and `ACPBackend`. Configured once at app launch.
    package static let shared = ChatGPTAccount(store: .unsupported, deferringLoad: true)

    package let changes = ChangeSignal()
    package private(set) var state: State = .signedOut { willSet { changes.send() } }
    package private(set) var error: String? { willSet { changes.send() } }

    private var store: ChatGPTCredentialStore
    private var transport: ChatGPTOAuth.Transport
    private var now: () -> Date
    private var browserFactory: (() -> Browser)?
    private var credential: ChatGPTCredential?
    private var loading: Task<Void, Never>?
    private var renewal: Task<ChatGPTCredential?, Never>?
    private var renewalTimer: Task<Void, Never>?
    private var signInTask: Task<Bool, Never>?
    private var signInAttempt = 0
    private var touched = false

    package init(store: ChatGPTCredentialStore = .unsupported,
                 transport: @escaping ChatGPTOAuth.Transport = ChatGPTOAuth.defaultTransport,
                 now: @escaping () -> Date = Date.init,
                 browser: (() -> Browser)? = nil,
                 deferringLoad: Bool = false) {
        self.store = store
        self.transport = transport
        self.now = now
        self.browserFactory = browser
        if !deferringLoad {
            let loaded = store.load()
            credential = loaded
            state = Self.state(for: loaded, now: now())
        }
    }

    /// Wires the Keychain store, HTTP transport, and Mac browser adapter once at app launch.
    package func configure(store: ChatGPTCredentialStore,
                           transport: @escaping ChatGPTOAuth.Transport = ChatGPTOAuth.defaultTransport,
                           browser: (() -> Browser)? = nil) {
        self.store = store
        self.transport = transport
        self.browserFactory = browser
        self.loading = nil
        self.touched = false
    }

    package var isSignedIn: Bool {
        if case .signedIn = state { return true }
        return false
    }

    package var currentCredential: ChatGPTCredential? { credential }

    private static func state(for credential: ChatGPTCredential?, now: Date) -> State {
        guard let credential else { return .signedOut }
        let label = credential.account ?? "your ChatGPT account"
        return .signedIn(account: label)
    }

    /// Loads the saved credential from the secret store off the main thread, so a Keychain dialog never stalls the UI.
    package func loadCredential() async {
        if loading == nil {
            let store = store
            loading = Task { [weak self] in
                let loaded = await Task.detached { store.load() }.value
                guard let self, !touched else { return }
                credential = loaded
                state = Self.state(for: loaded, now: now())
                if loaded != nil { scheduleRenewal() }
            }
        }
        await loading?.value
    }

    /// Runs the browser OAuth flow and stores the tokens in the Keychain. Returns true on success.
    @discardableResult
    package func signIn(browser: Browser? = nil) async -> Bool {
        guard state != .signingIn else { return false }
        guard let activeBrowser = browser ?? browserFactory?() else {
            error = "Browser sign-in is not available in this environment."
            return false
        }
        error = nil
        let previous = state
        state = .signingIn
        signInAttempt += 1
        let attempt = signInAttempt
        let transport = self.transport
        let now = self.now
        let store = self.store
        let task = Task<Bool, Never> { [weak self] in
            do {
                let oauth = ChatGPTOAuth(transport: transport)
                let redirect = try await activeBrowser.redirect()
                let verifier = ChatGPTOAuth.verifier()
                let stateValue = ChatGPTOAuth.verifier()
                let url = oauth.authorizationURL(redirect: redirect, challenge: ChatGPTOAuth.challenge(for: verifier), state: stateValue)
                let callback = try await activeBrowser.authorize(url)
                guard let self, attempt == self.signInAttempt else { return false }
                let code = try ChatGPTOAuth.code(from: callback, expectedState: stateValue)
                let saved = try await oauth.exchange(code: code, verifier: verifier, redirect: redirect, now: now())
                guard attempt == self.signInAttempt else { return false }
                guard store.save(saved), store.load()?.accessToken == saved.accessToken else {
                    throw ChatGPTOAuth.Failure(message: "ironpet could not save the ChatGPT sign-in to the Keychain.")
                }
                self.touched = true
                self.credential = saved
                self.error = nil
                self.state = Self.state(for: saved, now: now())
                self.scheduleRenewal()
                return true
            } catch {
                guard let self, attempt == self.signInAttempt else { return false }
                self.error = error.localizedDescription
                self.state = previous == .signingIn ? .signedOut : previous
                return false
            }
        }
        signInTask = task
        let ok = await task.value
        if attempt == signInAttempt { signInTask = nil }
        return ok
    }

    /// Cancels an in-flight browser sign-in without showing an error, releasing the loopback listener immediately.
    package func cancelSignIn() {
        guard state == .signingIn else { return }
        signInAttempt += 1
        signInTask?.cancel()
        signInTask = nil
        error = nil
        state = credential.map { Self.state(for: $0, now: now()) } ?? .signedOut
    }

    /// Removes the ChatGPT tokens from the Keychain and clears the signed-in state.
    package func signOut() {
        renewalTimer?.cancel()
        renewal?.cancel()
        signInAttempt += 1
        signInTask?.cancel()
        signInTask = nil
        store.delete()
        touched = true
        credential = nil
        error = nil
        state = .signedOut
    }

    /// Marks the current sign-in as expired (for example when OpenAI returns 401 during a chat turn).
    package func markExpired(message: String? = nil) {
        renewalTimer?.cancel()
        state = .expired(account: credential?.account)
        error = message ?? "Your ChatGPT sign-in expired. Sign in again."
    }

    /// Returns a usable credential, refreshing it first when it is expired or near expiry.
    /// Concurrent callers share one in-flight refresh. Returns nil when signed out or when refresh fails on an expired token.
    package func renewIfNeeded() async -> ChatGPTCredential? {
        await loadCredential()
        guard let current = credential else { return nil }
        let currentTime = now()
        if !current.needsRenewal(now: currentTime) {
            return current
        }
        if let renewal { return await renewal.value }
        let task = Task { [transport, now] () -> ChatGPTCredential? in
            do {
                let renewed = try await ChatGPTOAuth(transport: transport).renew(
                    refreshToken: current.refreshToken,
                    previousAccount: current.account,
                    now: now()
                )
                guard self.store.save(renewed) else {
                    self.error = "ironpet could not save the refreshed ChatGPT sign-in to the Keychain."
                    return current.isExpired(now: now()) ? nil : current
                }
                // A sign-out while the refresh was in flight wins.
                guard self.credential != nil else {
                    self.store.delete()
                    return nil
                }
                self.touched = true
                self.credential = renewed
                self.error = nil
                self.state = Self.state(for: renewed, now: now())
                return renewed
            } catch let failure as ChatGPTOAuth.Failure {
                if failure.isAuthRejected || current.isExpired(now: now()) {
                    self.state = .expired(account: current.account)
                    self.error = failure.message
                    return nil
                }
                // Transient network error while the current access token is still valid: keep using it.
                return current
            } catch {
                if current.isExpired(now: now()) {
                    self.state = .expired(account: current.account)
                    self.error = "Your ChatGPT sign-in expired. Sign in again."
                    return nil
                }
                return current
            }
        }
        renewal = task
        let result = await task.value
        renewal = nil
        if result != nil { scheduleRenewal() }
        return result
    }

    /// Schedules a background refresh 5 minutes before the current access token expires.
    package func scheduleRenewal() {
        renewalTimer?.cancel()
        guard let expiresAt = credential?.expiresAt else { return }
        let wait = max(30, expiresAt.timeIntervalSince(now()) - 300)
        renewalTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            _ = await self?.renewIfNeeded()
        }
    }

    /// Sample states for `--render-previews`.
    package func loadPreview(_ state: State, error: String? = nil) {
        self.touched = true
        self.state = state
        self.error = error
    }
}

#if canImport(Combine)
extension ChatGPTAccount: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
