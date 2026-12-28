import Foundation
import HTTPTypes

typealias RouteHandler = @Sendable (Request, RemoteContext) async throws -> Response

/// Runs around every route, matched or not.
protocol RouterMiddleware: Sendable {
    func handle(_ request: Request, context: RemoteContext, next: (Request, RemoteContext) async throws -> Response) async throws -> Response
}

/// What a socket route answers to an upgrade request.
enum ShouldUpgrade {
    case upgrade(HTTPFields)
    /// No upgrade, and the router answers the request as it would a plain GET (a missing or wrong token, answered 401).
    case dontUpgrade
    /// No upgrade, and the listener answers the request with this response. The router is not asked again: a second look at the same
    /// limits can come out differently when a socket closed or the rate window moved in between (the answer was 426 instead of 429).
    case refuse(Response)
}

/// Routes by method and path. A path segment `:name` matches any one segment and fills a parameter. A fixed segment beats a
/// parameter at the same place, so `/v1/pair/ask` wins over `/v1/pair/:id` whichever is added first.
final class Router: @unchecked Sendable {
    private struct Route {
        let method: HTTPTypes.HTTPRequest.Method
        let template: String
        let segments: [String]
        let handler: RouteHandler
    }

    struct SocketRoute: Sendable {
        let template: String
        let shouldUpgrade: @Sendable (Request, RemoteContext) -> ShouldUpgrade
        let handler: @Sendable (WebSocketInbound, WebSocketOutbound, WebSocketContext) async -> Void
    }

    private var routes: [Route] = []
    private var sockets: [SocketRoute] = []
    private var middleware: [any RouterMiddleware] = []

    init() {}

    func add(middleware: some RouterMiddleware) { self.middleware.append(middleware) }

    func get(_ path: String, _ handler: @escaping RouteHandler) { add(.get, path, handler) }
    func post(_ path: String, _ handler: @escaping RouteHandler) { add(.post, path, handler) }
    func put(_ path: String, _ handler: @escaping RouteHandler) { add(.put, path, handler) }
    func delete(_ path: String, _ handler: @escaping RouteHandler) { add(.delete, path, handler) }
    func patch(_ path: String, _ handler: @escaping RouteHandler) { add(.patch, path, handler) }

    private func add(_ method: HTTPTypes.HTTPRequest.Method, _ path: String, _ handler: @escaping RouteHandler) {
        routes.append(Route(method: method, template: path, segments: Self.split(path), handler: handler))
    }

    func ws(_ path: String, shouldUpgrade: @escaping @Sendable (Request, RemoteContext) -> ShouldUpgrade,
            _ handler: @escaping @Sendable (WebSocketInbound, WebSocketOutbound, WebSocketContext) async -> Void) {
        sockets.append(SocketRoute(template: path, shouldUpgrade: shouldUpgrade, handler: handler))
    }

    private static func split(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }

    private func match(_ method: HTTPTypes.HTTPRequest.Method, _ path: String) -> (route: Route, parameters: [String: String])? {
        let parts = Self.split(path)
        var best: (route: Route, parameters: [String: String], score: [Bool])?
        for route in routes where route.method == method && route.segments.count == parts.count {
            var parameters: [String: String] = [:]
            var score: [Bool] = []
            var matches = true
            for (pattern, part) in zip(route.segments, parts) {
                if pattern.hasPrefix(":") {
                    parameters[String(pattern.dropFirst())] = part
                    score.append(false)
                } else if pattern == part {
                    score.append(true)
                } else {
                    matches = false
                    break
                }
            }
            guard matches else { continue }
            if let current = best, !Self.better(score, than: current.score) { continue }
            best = (route, parameters, score)
        }
        return best.map { ($0.route, $0.parameters) }
    }

    /// Whether `a` has a fixed segment at the first place the two differ.
    private static func better(_ a: [Bool], than b: [Bool]) -> Bool {
        for (x, y) in zip(a, b) where x != y { return x }
        return false
    }

    /// A request a front passed on says where it came from. Such a request is never from this machine, whoever connected to the front.
    /// Any `X-Forwarded-*` or `Tailscale-*` header counts, and so do the other headers fronts and CDNs use for the client's address.
    static func forwarded(_ headers: HTTPFields) -> Bool {
        let named: Set<String> = ["forwarded", "x-real-ip", "via", "x-client-ip", "true-client-ip", "cf-connecting-ip", "x-original-forwarded-for"]
        return headers.contains { field in
            let name = field.name.canonicalName
            return named.contains(name) || name.hasPrefix("x-forwarded-") || name.hasPrefix("tailscale-")
        }
    }

    /// The template of the route a request would reach, so the connection knows the body limit before it reads the body.
    func template(method: HTTPTypes.HTTPRequest.Method, path: String) -> String? { match(method, path)?.route.template }

    func socket(path: String) -> SocketRoute? {
        let parts = Self.split(path)
        return sockets.first { Self.split($0.template) == parts }
    }

    /// Runs the middleware around the route. No route answers 404, from inside the middleware, so the gate still asks for a token first.
    func respond(_ request: Request, fromLoopback: Bool = false) async -> Response {
        var context = RemoteContext()
        context.local = fromLoopback && !Self.forwarded(request.headers)
        let found = match(request.method, request.uri.path)
        if let found {
            context.endpointPath = found.route.template
            context.parameters = Parameters(values: found.parameters)
        }
        let notFound: RouteHandler = { _, _ in throw HTTPResponseError(status: .notFound) }
        let handler: RouteHandler = found?.route.handler ?? notFound
        do {
            return try await run(middleware[...], request, context, handler)
        } catch {
            return RemoteServer.errorResponse(error)
        }
    }

    private func run(_ rest: ArraySlice<any RouterMiddleware>, _ request: Request, _ context: RemoteContext, _ handler: @escaping RouteHandler) async throws -> Response {
        guard let first = rest.first else { return try await handler(request, context) }
        return try await first.handle(request, context: context) { request, context in
            try await self.run(rest.dropFirst(), request, context, handler)
        }
    }
}
