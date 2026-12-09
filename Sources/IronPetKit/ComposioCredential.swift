import Foundation

/// What IronPet holds to reach Composio: a browser sign-in (an access token it renews) or the user's own API key.
public struct ComposioCredential: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case signIn, apiKey }

    public var kind: Kind
    /// The access token for a sign-in, or the API key.
    public var secret: String
    public var refreshToken: String?
    /// When the access token stops working. Nil for an API key.
    public var expiresAt: Date?
    /// The OAuth client IronPet registered, and where it renews, kept so a renewal needs no discovery.
    public var clientID: String?
    public var tokenEndpoint: URL?
    /// The account's email when Composio reports one, shown in Settings.
    public var account: String?

    public init(kind: Kind, secret: String, refreshToken: String? = nil, expiresAt: Date? = nil, clientID: String? = nil,
                 tokenEndpoint: URL? = nil, account: String? = nil) {
        self.kind = kind
        self.secret = secret
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.tokenEndpoint = tokenEndpoint
        self.account = account
    }

    /// The email or name in an access token that is a JWT, or nil for any other token. The token is only read, not verified.
    public static func email(inToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return ["email", "preferred_username", "name"].compactMap { claims[$0] as? String }.first { !$0.isEmpty }
    }

    /// True when the access token has expired or will within `leeway` seconds.
    public func needsRenewal(now: Date = Date(), leeway: TimeInterval = 120) -> Bool {
        guard kind == .signIn, let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) < leeway
    }
}

/// Where a Composio credential is kept. The Mac keeps it in its secret store and the iPhone in the Keychain.
public protocol ComposioCredentialStoring: Sendable {
    func load() -> ComposioCredential?
    @discardableResult func save(_ credential: ComposioCredential) -> Bool
    func delete()
}
