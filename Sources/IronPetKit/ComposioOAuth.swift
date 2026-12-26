import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Composio Connect's browser sign-in: `MCPOAuth` against `connect.composio.dev/mcp`, with Composio's wording in its errors and its
/// original discovery requests (the root documents only). `ComposioAccount` and the iPhone app use this type.
public struct ComposioOAuth: Sendable {
    public typealias Transport = MCPOAuth.Transport
    public typealias Failure = MCPOAuth.Failure
    public typealias Endpoints = MCPOAuth.Endpoints
    public typealias Tokens = MCPOAuth.Tokens

    public static let mcpURL = URL(string: "https://connect.composio.dev/mcp")!
    public static let clientName = MCPOAuth.clientName

    public init(resource: URL = ComposioOAuth.mcpURL, transport: @escaping Transport) {
        base = MCPOAuth(resource: resource, name: "Composio", rootOnlyDiscovery: true, transport: transport)
    }

    private var base: MCPOAuth
    public var resource: URL { base.resource }

    public static func verifier() -> String { MCPOAuth.verifier() }
    public static func challenge(for verifier: String) -> String { MCPOAuth.challenge(for: verifier) }
    public static func base64URL(_ data: Data) -> String { MCPOAuth.base64URL(data) }

    public func discover() async throws -> Endpoints { try await base.discover() }
    public func register(at endpoint: URL, redirect: String) async throws -> String { try await base.register(at: endpoint, redirect: redirect) }
    public func authorizationURL(endpoints: Endpoints, clientID: String, redirect: String, challenge: String, state: String) -> URL {
        base.authorizationURL(endpoints: endpoints, clientID: clientID, redirect: redirect, challenge: challenge, state: state)
    }
    public static func code(from callback: URL, expectedState: String) throws -> String {
        try MCPOAuth.code(from: callback, expectedState: expectedState, name: "Composio")
    }
    public func exchange(code: String, verifier: String, clientID: String, redirect: String, endpoints: Endpoints, now: Date = Date()) async throws -> Tokens {
        try await base.exchange(code: code, verifier: verifier, clientID: clientID, redirect: redirect, endpoints: endpoints, now: now)
    }
    public func renew(refreshToken: String, clientID: String, tokenEndpoint: URL, now: Date = Date()) async throws -> Tokens {
        try await base.renew(refreshToken: refreshToken, clientID: clientID, tokenEndpoint: tokenEndpoint, now: now)
    }
}
