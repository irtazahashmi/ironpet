#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One HTTP answer with its headers. The sign-in reads `WWW-Authenticate` from it and the MCP client reads `Mcp-Session-Id`.
public struct MCPHTTPResponse: Sendable {
    public var data: Data
    public var status: Int
    /// Header names in lowercase.
    public var headers: [String: String]
    public init(data: Data, status: Int, headers: [String: String] = [:]) {
        self.data = data
        self.status = status
        self.headers = headers
    }
}

/// The standard MCP authorization flow (RFC 9728 and RFC 8414 discovery, RFC 7591 client registration, PKCE, RFC 7009 revocation) against
/// any MCP server. IronPet is a public client with a loopback redirect, so it holds no secret and needs no IronPet server. `name` is how
/// error texts call the server. The network goes through the transport, so tests answer it.
public struct MCPOAuth: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    public typealias FullTransport = @Sendable (URLRequest) async throws -> MCPHTTPResponse

    public struct Failure: LocalizedError, Equatable {
        public var message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public struct Endpoints: Equatable, Sendable {
        public var authorization: URL
        public var token: URL
        public var registration: URL?
        /// Where a token is revoked (RFC 7009), when the server's metadata names one.
        public var revocation: URL?
        public init(authorization: URL, token: URL, registration: URL? = nil, revocation: URL? = nil) {
            self.authorization = authorization; self.token = token; self.registration = registration; self.revocation = revocation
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

    public static let clientName = "IronPet"

    /// - `rootOnlyDiscovery`: look for the protected-resource document at the host's root only, and for the authorization-server document
    ///   at the root form only. Composio's sign-in is that way, and its requests must not change.
    public init(resource: URL, name: String, rootOnlyDiscovery: Bool = false, transport: @escaping FullTransport) {
        self.resource = resource
        self.name = name
        self.rootOnlyDiscovery = rootOnlyDiscovery
        self.send = transport
    }

    public init(resource: URL, name: String, rootOnlyDiscovery: Bool = false, transport: @escaping Transport) {
        self.init(resource: resource, name: name, rootOnlyDiscovery: rootOnlyDiscovery, transport: { request in
            let (data, status) = try await transport(request)
            return MCPHTTPResponse(data: data, status: status)
        })
    }

    public var resource: URL
    public var name: String
    public var rootOnlyDiscovery: Bool
    private var send: FullTransport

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

    /// The URL of a well-known document for `base`, in the RFC 8615 form that puts the suffix between the host and the path.
    static func wellKnown(_ suffix: String, for base: URL, withPath: Bool) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        let path = withPath ? base.path : ""
        parts.path = "/.well-known/\(suffix)" + (path == "/" ? "" : path)
        parts.query = nil
        parts.fragment = nil
        return parts.url ?? base
    }

    /// The `resource_metadata` address in a `WWW-Authenticate` header value, such as `Bearer resource_metadata="https://..."`.
    static func resourceMetadata(inChallenge header: String) -> URL? {
        guard let range = header.range(of: "resource_metadata=") else { return nil }
        var rest = header[range.upperBound...]
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            rest = rest[..<(rest.firstIndex(of: "\"") ?? rest.endIndex)]
        } else {
            rest = rest[..<(rest.firstIndex(where: { $0 == "," || $0 == " " }) ?? rest.endIndex)]
        }
        return URL(string: String(rest))
    }

    /// The server's authorization endpoints. Follows the protected-resource document to its authorization server when it names one.
    /// The document is looked for at the path form first (`/.well-known/oauth-protected-resource/mcp`), then at the root, then at the
    /// address a 401 answer names in `WWW-Authenticate`.
    public func discover() async throws -> Endpoints {
        var issuer = URL(string: "/", relativeTo: resource)!.absoluteURL
        var candidates: [URL] = []
        if rootOnlyDiscovery {
            candidates = [Self.wellKnown("oauth-protected-resource", for: resource, withPath: false)]
        } else {
            candidates = [Self.wellKnown("oauth-protected-resource", for: resource, withPath: true),
                          Self.wellKnown("oauth-protected-resource", for: resource, withPath: false)]
        }
        var document: [String: Any]?
        for candidate in candidates.reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } } {
            if let found = try? await json(candidate) { document = found; break }
        }
        if document == nil, !rootOnlyDiscovery, let hinted = await challengeMetadataURL() {
            document = try? await json(hinted)
        }
        if let first = (document?["authorization_servers"] as? [String])?.first, let url = URL(string: first) { issuer = url }

        let metadata: [String: Any]
        if rootOnlyDiscovery {
            metadata = try await json(URL(string: "/.well-known/oauth-authorization-server", relativeTo: issuer)!.absoluteURL)
        } else {
            var found: [String: Any]?
            var lastError: Error?
            let hasPath = !(issuer.path.isEmpty || issuer.path == "/")
            let urls = (hasPath ? [Self.wellKnown("oauth-authorization-server", for: issuer, withPath: true)] : [])
                + [Self.wellKnown("oauth-authorization-server", for: issuer, withPath: false),
                   Self.wellKnown("openid-configuration", for: issuer, withPath: false)]
            for url in urls {
                do { found = try await json(url); break } catch { lastError = error }
            }
            guard let found else { throw lastError ?? Failure(message: "\(name)'s sign-in page did not describe where to sign in.") }
            metadata = found
        }
        guard let authorization = (metadata["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (metadata["token_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw Failure(message: "\(name)'s sign-in page did not describe where to sign in.")
        }
        return Endpoints(authorization: authorization, token: token,
                         registration: (metadata["registration_endpoint"] as? String).flatMap(URL.init(string:)),
                         revocation: (metadata["revocation_endpoint"] as? String).flatMap(URL.init(string:)))
    }

    /// The protected-resource address the server names when an unauthenticated request gets a 401.
    private func challengeMetadataURL() async -> URL? {
        var request = URLRequest(url: resource)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-03-26", "capabilities": [String: Any](), "clientInfo": ["name": Self.clientName, "version": "1"]]])
        guard let response = try? await send(request), response.status == 401,
              let header = response.headers["www-authenticate"] else { return nil }
        return Self.resourceMetadata(inChallenge: header)
    }

    /// Registers IronPet as a client for `redirect` and returns its id.
    public func register(at endpoint: URL, redirect: String) async throws -> String {
        let body: [String: Any] = ["client_name": Self.clientName, "redirect_uris": [redirect], "grant_types": ["authorization_code", "refresh_token"],
                                   "response_types": ["code"], "token_endpoint_auth_method": "none"]
        let object = try await json(endpoint, post: .json(body))
        guard let id = object["client_id"] as? String, !id.isEmpty else { throw Failure(message: "\(name) did not accept the sign-in request.") }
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
    public static func code(from callback: URL, expectedState: String, name: String = "The server") throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") { throw Failure(message: value("error_description") ?? "\(name) sign-in failed: \(error)") }
        guard value("state") == expectedState else { throw Failure(message: "The sign-in answer did not match the request. Try again.") }
        guard let code = value("code"), !code.isEmpty else { throw Failure(message: "\(name) sent no sign-in code.") }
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

    /// Tells the server to stop honouring `token` (RFC 7009). A server answers 200 with an empty body, so only the status counts.
    public func revoke(token: String, clientID: String, endpoint: URL, isRefreshToken: Bool = true) async throws {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(["token": token, "client_id": clientID, "token_type_hint": isRefreshToken ? "refresh_token" : "access_token"])
        let response = try await send(request)
        guard (200..<300).contains(response.status) else { throw Failure(message: "\(name) answered \(response.status) when revoking the sign-in.") }
    }

    private func tokens(at endpoint: URL, form: [String: String], now: Date) async throws -> Tokens {
        let object = try await json(endpoint, post: .form(form))
        guard let access = object["access_token"] as? String, !access.isEmpty else {
            throw Failure(message: (object["error_description"] as? String) ?? "\(name) sent no access token.")
        }
        let lifetime = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init)
        return Tokens(access: access, refresh: object["refresh_token"] as? String, expiresAt: lifetime.map { now.addingTimeInterval($0) })
    }

    // MARK: HTTP

    private enum Body {
        case json([String: Any]), form([String: String])
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=")
        return Data(fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }.joined(separator: "&").utf8)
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
            request.httpBody = Self.formBody(fields)
        case nil:
            break
        }
        let response = try await send(request)
        let object = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any]
        guard (200..<300).contains(response.status), let object else {
            let detail = (object?["error_description"] as? String) ?? (object?["error"] as? String)
            throw Failure(message: "\(name) answered \(response.status)" + (detail.map { ": \($0)" } ?? "."))
        }
        return object
    }
}
