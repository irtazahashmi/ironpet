import Foundation

/// What IronPet holds to reach Composio: a browser sign-in (an access token it renews) or the user's own API key.
package struct ComposioCredential: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case signIn, apiKey }

    package var kind: Kind
    /// The access token for a sign-in, or the API key.
    package var secret: String
    package var refreshToken: String?
    /// When the access token stops working. Nil for an API key.
    package var expiresAt: Date?
    /// The OAuth client IronPet registered, and where it renews, kept so a renewal needs no discovery.
    package var clientID: String?
    package var tokenEndpoint: URL?
    /// The account's email when Composio reports one, shown in Settings.
    package var account: String?

    package init(kind: Kind, secret: String, refreshToken: String? = nil, expiresAt: Date? = nil, clientID: String? = nil,
                 tokenEndpoint: URL? = nil, account: String? = nil) {
        self.kind = kind
        self.secret = secret
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.tokenEndpoint = tokenEndpoint
        self.account = account
    }

    /// True when the access token has expired or will within `leeway` seconds.
    package func needsRenewal(now: Date = Date(), leeway: TimeInterval = 120) -> Bool {
        guard kind == .signIn, let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) < leeway
    }
}

/// The credential in the secret store (service `ironpet.composio`), never in `~/.ironpet`.
package struct ComposioCredentialStore: Sendable {
    package init(store: SecretStore) {
        self.store = store
    }

    package static let service = "ironpet.composio"
    package static let account = "credential"

    package var store: SecretStore

    package static var unsupported: ComposioCredentialStore { ComposioCredentialStore(store: UnsupportedSecretStore()) }

    package func load() -> ComposioCredential? {
        // An automated run must never wait on a Keychain approval dialog.
        if CommandLine.arguments.contains("--test-mode") { return nil }
        guard let data = try? store.get(service: Self.service, account: Self.account) else { return nil }
        return try? JSONDecoder().decode(ComposioCredential.self, from: data)
    }

    @discardableResult
    package func save(_ credential: ComposioCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        do {
            try store.set(data, service: Self.service, account: Self.account)
            return true
        } catch {
            return false
        }
    }

    package func delete() {
        try? store.delete(service: Self.service, account: Self.account)
    }
}
