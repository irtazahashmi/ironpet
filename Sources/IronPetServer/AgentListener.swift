import Foundation
import HTTPTypes
import IronPetCore
import NIOCore
import NIOFoundationCompat

/// The loopback listener a host's agents reach through the `ironpet mcp` stdio bridge. It serves the MCP routes only, on 127.0.0.1, and
/// answers every request that lacks the local token with 401. The Mac app has its own listener for this; the host has none, so this is
/// the same endpoint over the host's plain sockets.
@MainActor
package final class AgentListener {
    /// What the listener passes on for a request that carried the token: the path, the body and the two headers the bridge sets.
    package typealias Handler = @Sendable (_ path: String, _ body: Data, _ caller: String?, _ agent: String?) async -> (status: String, body: Data)

    nonisolated static let tokenHeader = HTTPField.Name("x-ironpet-token")!
    private let token: String
    private let transport: RemoteTransport
    private let handler: Handler
    private var listener: HTTPListener?

    package init(token: String, transport: RemoteTransport, handler: @escaping Handler) {
        self.token = token
        self.transport = transport
        self.handler = handler
    }

    /// Binds 127.0.0.1 on `port` (0 picks a free one) and returns the port.
    package func start(port: Int = 0) async throws -> Int {
        if let listener, let bound = listener.port { return bound }
        let router = Router()
        router.add(middleware: LocalTokenGate(token: token))
        let handler = handler
        for path in ["/mcp", MCPEndpoint.jobPath, MCPEndpoint.reviewPath] {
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
