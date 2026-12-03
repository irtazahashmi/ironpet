#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Composio Connect's browser sign-in: the standard MCP authorization flow (RFC 9728 and RFC 8414 discovery, RFC 7591 client
/// registration, PKCE) against `connect.composio.dev/mcp`. IronPet is a public client with a loopback redirect, so it holds no
/// secret and needs no IronPet server. The network goes through `transport`, so tests answer it.
public struct ComposioOAuth: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    public struct Failure: LocalizedError, Equatable {
        public var message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public struct Endpoints: Equatable, Sendable {
        public var authorization: URL
        public var token: URL
        public var registration: URL?
        public init(authorization: URL, token: URL, registration: URL? = nil) {
            self.authorization = authorization; self.token = token; self.registration = registration
        }
    }

    public struct Tokens: Equatable, Sendable {
        public var access: String
        public var refresh: String?
        public var expiresAt: Date?
        public init(access: String, refresh: String? = nil, expiresAt: Date? = nil) {
            self.access = access; self.refresh = refresh; self.expiresAt = expiresAt
        }
    }

    public static let mcpURL = URL(string: "https://connect.composio.dev/mcp")!
    public static let clientName = "IronPet"

    public init(resource: URL = ComposioOAuth.mcpURL, transport: @escaping Transport) {
        self.resource = resource
        self.transport = transport
    }

    public var resource: URL
    public var transport: Transport

    // MARK: PKCE

    public static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return base64URL(Data(bytes))
    }

    public static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Discovery and registration

    /// The server's authorization endpoints. Follows the protected-resource document to its authorization server when it names one.
    public func discover() async throws -> Endpoints {
        var issuer = URL(string: "/", relativeTo: resource)!.absoluteURL
        if let document = try? await json(URL(string: "/.well-known/oauth-protected-resource", relativeTo: resource)!.absoluteURL),
           let first = (document["authorization_servers"] as? [String])?.first, let url = URL(string: first) {
            issuer = url
        }
        let metadata = try await json(URL(string: "/.well-known/oauth-authorization-server", relativeTo: issuer)!.absoluteURL)
        guard let authorization = (metadata["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (metadata["token_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw Failure(message: "Composio's sign-in page did not describe where to sign in.")
        }
        return Endpoints(authorization: authorization, token: token,
                         registration: (metadata["registration_endpoint"] as? String).flatMap(URL.init(string:)))
    }

    /// Registers IronPet as a client for `redirect` and returns its id.
    public func register(at endpoint: URL, redirect: String) async throws -> String {
        let body: [String: Any] = ["client_name": Self.clientName, "redirect_uris": [redirect], "grant_types": ["authorization_code", "refresh_token"],
                                   "response_types": ["code"], "token_endpoint_auth_method": "none"]
        let object = try await json(endpoint, post: .json(body))
        guard let id = object["client_id"] as? String, !id.isEmpty else { throw Failure(message: "Composio did not accept the sign-in request.") }
        return id
    }

    public func authorizationURL(endpoints: Endpoints, clientID: String, redirect: String, challenge: String, state: String) -> URL {
        var parts = URLComponents(url: endpoints.authorization, resolvingAgainstBaseURL: false)!
        parts.queryItems = (parts.queryItems ?? []) + [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "resource", value: resource.absoluteString),
        ]
        return parts.url!
    }

    /// The code from the redirect, after checking `state`. Throws the server's own error text when the user declined.
    public static func code(from callback: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") { throw Failure(message: value("error_description") ?? "Composio sign-in failed: \(error)") }
        guard value("state") == expectedState else { throw Failure(message: "The sign-in answer did not match the request. Try again.") }
        guard let code = value("code"), !code.isEmpty else { throw Failure(message: "Composio sent no sign-in code.") }
        return code
    }

    // MARK: Tokens

    public func exchange(code: String, verifier: String, clientID: String, redirect: String, endpoints: Endpoints, now: Date = Date()) async throws -> Tokens {
        try await tokens(at: endpoints.token, form: ["grant_type": "authorization_code", "code": code, "code_verifier": verifier,
                                                      "client_id": clientID, "redirect_uri": redirect, "resource": resource.absoluteString], now: now)
    }

    /// A new access token from the refresh token. A server that sends no new refresh token keeps the old one.
    public func renew(refreshToken: String, clientID: String, tokenEndpoint: URL, now: Date = Date()) async throws -> Tokens {
        var renewed = try await tokens(at: tokenEndpoint, form: ["grant_type": "refresh_token", "refresh_token": refreshToken,
                                                                  "client_id": clientID, "resource": resource.absoluteString], now: now)
        if renewed.refresh == nil { renewed.refresh = refreshToken }
        return renewed
    }

    private func tokens(at endpoint: URL, form: [String: String], now: Date) async throws -> Tokens {
        let object = try await json(endpoint, post: .form(form))
        guard let access = object["access_token"] as? String, !access.isEmpty else {
            throw Failure(message: (object["error_description"] as? String) ?? "Composio sent no access token.")
        }
        let lifetime = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init)
        return Tokens(access: access, refresh: object["refresh_token"] as? String, expiresAt: lifetime.map { now.addingTimeInterval($0) })
    }

    // MARK: HTTP

    private enum Body {
        case json([String: Any]), form([String: String])
    }

    private func json(_ url: URL, post body: Body? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch body {
        case .json(let object)?:
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: object)
        case .form(let fields)?:
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&+=")
            request.httpBody = Data(fields.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }.joined(separator: "&").utf8)
        case nil:
            break
        }
        let (data, status) = try await transport(request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let object else {
            let detail = (object?["error_description"] as? String) ?? (object?["error"] as? String)
            throw Failure(message: "Composio answered \(status)" + (detail.map { ": \($0)" } ?? "."))
        }
        return object
    }
}
