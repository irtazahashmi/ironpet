import Foundation
import HTTPTypes
import IronPetCore
import NIOCore
import NIOFoundationCompat

/// The loopback listener a host's agents reach through the `ironpet mcp` stdio bridge, the hook script (`POST /event`) and the CLI
/// subcommands (`/automations`, `/tasks`, `/inbox`, `/memory`, `/notifications`). It binds 127.0.0.1 and answers every request that lacks
/// the local token with 401. The Mac app has its own listener for this (`EventServer`); the host has none, so this is the same endpoint
/// over the host's plain sockets.
@MainActor
package final class AgentListener {
    /// What the listener passes on for a request that carried the token: the path, the body and the two headers the bridge sets.
    package typealias Handler = @Sendable (_ path: String, _ body: Data, _ caller: String?, _ agent: String?) async -> (status: String, body: Data)

    /// What the listener does with a hook event: the Mac app's `store.ingest`. Runs on the main actor.
    package typealias EventHandler = @MainActor (HookEvent) -> Void
    /// The body of `GET /status`, built on the main actor.
    package typealias StatusProvider = @MainActor () -> Data

    /// The paths the CLI subcommands post to, answered by the same handler as `/mcp`.
    nonisolated static let cliPaths = ["/automations", "/tasks", "/inbox", "/memory", "/notifications"]

    nonisolated static let tokenHeader = HTTPField.Name("x-ironpet-token")!
    private let token: String
    private let transport: RemoteTransport
    private let handler: Handler
    private let events: EventHandler?
    private let status: StatusProvider?
    private var listener: HTTPListener?

    package init(token: String, transport: RemoteTransport, events: EventHandler? = nil, status: StatusProvider? = nil,
                 handler: @escaping Handler) {
        self.token = token
        self.transport = transport
        self.handler = handler
        self.events = events
        self.status = status
    }

    /// Binds 127.0.0.1 on `port` (0 picks a free one) and returns the port.
    package func start(port: Int = 0) async throws -> Int {
        if let listener, let bound = listener.port { return bound }
        let router = Router()
        router.add(middleware: LocalTokenGate(token: token))
        let handler = handler
        for path in ["/mcp", MCPEndpoint.jobPath, MCPEndpoint.reviewPath] + Self.cliPaths {
            router.post(path) { request, _ in
                let body = try await request.body.collect(upTo: RemoteServer.maxBody)
                let caller = request.headers[HTTPField.Name(MCPEndpoint.callerHeader)!]
                let agent = request.headers[HTTPField.Name(MCPEndpoint.agentHeader)!]
                let answer = await handler(request.uri.path, Data(buffer: body), caller, agent)
                let code = Int(answer.status.prefix(3)) ?? 500
                return Response(status: HTTPResponse.Status(code: code), headers: [.contentType: "application/json"],
                                body: .init(byteBuffer: ByteBuffer(bytes: answer.body)))
            }
        }
        if let events {
            router.post("/event") { request, _ in
                let body = try await request.body.collect(upTo: RemoteServer.maxBody)
                var headers: [String: String] = [:]
                for field in request.headers { headers[field.name.canonicalName] = field.value }
                guard let event = HookEvent(request: HTTPRequest(method: "POST", path: "/event", headers: headers, body: Data(buffer: body))) else {
                    return Response(status: .badRequest)
                }
                await MainActor.run { events(event) }
                return Response(status: .noContent)
            }
        }
        if let status {
            router.get("/status") { _, _ in
                let body = await MainActor.run { status() }
                return Response(status: .ok, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: body)))
            }
        }
        let started = try await HTTPListener.start(host: "127.0.0.1", port: port, router: router, bind: transport.bind)
        listener = started
        return started.port ?? port
    }

    package func stop() async {
        let running = listener
        listener = nil
        await running?.stop()
    }

    /// The token and the loopback address both have to match. A request through a front, which names its origin, is refused too.
    private struct LocalTokenGate: RouterMiddleware {
        let token: String

        func handle(_ request: Request, context: RemoteContext, next: (Request, RemoteContext) async throws -> Response) async throws -> Response {
            guard context.local, let sent = request.headers[AgentListener.tokenHeader], RemoteHash.equal(sent, token) else {
                return Response(status: .unauthorized)
            }
            return try await next(request, context)
        }
    }
}
