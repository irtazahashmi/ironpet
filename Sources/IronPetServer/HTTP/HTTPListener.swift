import Foundation
import HTTPTypes
import IronPetCore
import NIOCore
import NIOHTTP1
import NIOWebSocket

/// How a listener gets its socket. The Mac app binds on Network.framework, with TLS options for the HTTPS listener. The host binds a
/// plain NIO socket.
typealias ChannelInitializer = @Sendable (Channel) -> EventLoopFuture<Void>
typealias Binder = @Sendable (_ host: String, _ port: Int, _ initializer: @escaping ChannelInitializer) -> EventLoopFuture<Channel>

/// One listening socket that speaks HTTP/1.1 and upgrades the socket routes to WebSocket.
final class HTTPListener: @unchecked Sendable {
    private let router: Router
    /// Every connection here counts as forwarded, whatever its address: the bundled TLS front connects to this listener, and the front
    /// reads no HTTP, so it cannot add a forwarding header. See `RemoteServer.frontPort`.
    private let forwarded: Bool
    private let lock = NSLock()
    private var children: [ObjectIdentifier: Channel] = [:]
    private var channel: Channel?

    private init(router: Router, forwarded: Bool) {
        self.router = router
        self.forwarded = forwarded
    }

    /// Binds and returns once the socket listens.
    static func start(host: String, port: Int, router: Router, bind: Binder, forwarded: Bool = false) async throws -> HTTPListener {
        let listener = HTTPListener(router: router, forwarded: forwarded)
        let bound = try await bind(host, port) { [listener] channel in listener.configure(channel) }.get()
        listener.channel = bound
        return listener
    }

    var port: Int? { channel?.localAddress?.port }

    /// Closes the listening socket and every connection it accepted.
    func stop() async {
        let open = lock.withLock { Array(children.values) }
        try? await channel?.close().get()
        for child in open { child.close(promise: nil) }
    }

    private func configure(_ channel: Channel) -> EventLoopFuture<Void> {
        let router = router
        let connection = HTTPConnection(router: router, forwarded: forwarded)
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 1 << 14,
            automaticErrorHandling: true,
            shouldUpgrade: { channel, head in
                let request = HTTPListener.request(head, body: RequestBody())
                guard let route = router.socket(path: request.uri.path) else { return channel.eventLoop.makeSucceededFuture(nil) }
                switch route.shouldUpgrade(request, RemoteContext()) {
                case .upgrade:
                    return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                case .dontUpgrade:
                    return channel.eventLoop.makeSucceededFuture(nil)
                case .refuse(let response):
                    // The pipeline hands this request to `connection` next, on this event loop.
                    connection.refuse(with: response)
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
            },
            upgradePipelineHandler: { channel, head in
                let request = HTTPListener.request(head, body: RequestBody())
                guard let route = router.socket(path: request.uri.path) else { return channel.eventLoop.makeFailedFuture(ChannelError.inappropriateOperationForState) }
                let socket = WebSocketConnection(channel: channel)
                return channel.pipeline.addHandler(socket).map {
                    socket.run(context: WebSocketContext(request: request), handler: route.handler)
                }
            })
        let configuration: NIOHTTPServerUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { context in
            context.pipeline.removeHandler(connection, promise: nil)
        })
        lock.withLock { children[ObjectIdentifier(channel)] = channel }
        channel.closeFuture.whenComplete { [weak self] _ in self?.lock.withLock { _ = self?.children.removeValue(forKey: ObjectIdentifier(channel)) } }
        return channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: true, withServerUpgrade: configuration, withErrorHandling: true).flatMap {
            channel.pipeline.addHandler(connection)
        }
    }

    static func request(_ head: HTTPRequestHead, body: RequestBody) -> Request {
        var fields = HTTPFields()
        for (name, value) in head.headers {
            if let field = HTTPField.Name(name) { fields.append(HTTPField(name: field, value: value)) }
        }
        // A method the router does not know (PROPFIND, say) must not be served as a GET, so it becomes one no route has.
        let method = HTTPTypes.HTTPRequest.Method(head.method.rawValue) ?? HTTPTypes.HTTPRequest.Method("X-UNSUPPORTED")!
        return Request(method: method, target: head.uri, headers: fields, body: body)
    }
}

/// Reads one request at a time (the pipeline handler holds the next until the answer is written), runs it on the router and writes the
/// answer. A connection stays open for the next request unless the request or an oversize body says otherwise.
final class HTTPConnection: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: Router
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var limit = RemoteServer.maxBody
    /// The request was answered before it ended, because its body is over the limit. The rest of it is dropped and the connection closes.
    private var answered = false
    /// How much of an oversize body was read and dropped. A client that sends the whole body can then read the 413 instead of a reset.
    private var dropped = 0
    private var requestEnded = false
    private var responseWritten = false
    private static let maxDropped = 256 << 20
    /// For `IRONPET_HTTP_TRACE`: the reads and bytes of the body of this request.
    private var traceReads = 0
    private var traceBytes = 0
    private static let trace = ProcessInfo.processInfo.environment["IRONPET_HTTP_TRACE"] != nil

    private let forwarded: Bool
    /// The answer to a refused upgrade request, set by the upgrade check and used for the request that follows it on this connection.
    private var refusal: Response?

    func refuse(with response: Response) { refusal = response }

    init(router: Router, forwarded: Bool = false) {
        self.router = router
        self.forwarded = forwarded
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body = ByteBuffer()
            traceReads = 0
            traceBytes = 0
            if Self.trace { print("HTTP head \(head.method) \(URI(head.uri).path) length \(head.headers.first(name: "content-length") ?? "-")") }
            answered = false
            dropped = 0
            requestEnded = false
            responseWritten = false
            let method = HTTPTypes.HTTPRequest.Method(head.method.rawValue) ?? HTTPTypes.HTTPRequest.Method("X-UNSUPPORTED")!
            let template = router.template(method: method, path: URI(head.uri).path) ?? ""
            limit = RemoteServer.largeBodyRoutes.contains(template) ? RemoteUploads.maxBytes : RemoteServer.maxBody
            if let declared = head.headers.first(name: "content-length").flatMap(Int.init), declared > limit {
                // The gate answers 413 without waiting for a body that is never read.
                respond(context, exceeded: true)
            }
        case .body(var part):
            traceReads += 1
            traceBytes += part.readableBytes
            if answered {
                dropped += part.readableBytes
                if dropped > Self.maxDropped { context.close(promise: nil) }
                return
            }
            guard head != nil else { return }
            if body.readableBytes + part.readableBytes > limit {
                respond(context, exceeded: true)
            } else {
                body.writeBuffer(&part)
            }
        case .end:
            if Self.trace { print("HTTP end after \(traceReads) reads, \(traceBytes) bytes") }
            if answered {
                requestEnded = true
                if responseWritten { context.close(promise: nil) }
                return
            }
            guard head != nil else { return }
            respond(context, exceeded: false)
        }
    }

    private func respond(_ context: ChannelHandlerContext, exceeded: Bool) {
        guard let head else { return }
        self.head = nil
        answered = exceeded
        let request = HTTPListener.request(head, body: RequestBody(buffer: exceeded ? ByteBuffer() : body, exceeded: exceeded))
        let keepAlive = head.isKeepAlive && !exceeded
        // An oversize body is read and dropped, and the connection closes at its end.
        let isHead = head.method == .HEAD
        let router = router
        let loopback = !forwarded && Self.isLoopback(context.channel.remoteAddress)
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let version = head.version
        let refusal = refusal
        self.refusal = nil
        Task {
            let response: Response
            if let refusal { response = refusal } else { response = await router.respond(request, fromLoopback: loopback) }
            loop.execute {
                let done = Self.write(response, version: version, keepAlive: keepAlive, closeNow: keepAlive == false && !exceeded, isHead: isHead, context: bound.value)
                guard exceeded else { return }
                done.whenComplete { _ in
                    self.responseWritten = true
                    if self.requestEnded { bound.value.close(promise: nil) }
                }
            }
        }
    }

    /// The peer of the TCP connection is 127.0.0.0/8, `::1` or an IPv4-mapped loopback address. Nothing known is not loopback.
    static func isLoopback(_ address: SocketAddress?) -> Bool {
        guard let text = address?.ipAddress else { return false }
        if text == "::1" { return true }
        let v4 = text.lowercased().hasPrefix("::ffff:") ? String(text.dropFirst(7)) : text
        return v4.hasPrefix("127.") && v4.split(separator: ".").count == 4
    }

    @discardableResult
    private static func write(_ response: Response, version: HTTPVersion, keepAlive: Bool, closeNow: Bool, isHead: Bool, context: ChannelHandlerContext) -> EventLoopFuture<Void> {
        var headers = HTTPHeaders()
        for field in response.headers { headers.add(name: field.name.rawName, value: field.value) }
        let code = response.status.code
        let bodyAllowed = code != 204 && code != 304 && code >= 200
        if bodyAllowed { headers.replaceOrAdd(name: "content-length", value: String(response.body.buffer.readableBytes)) }
        if !keepAlive { headers.replaceOrAdd(name: "connection", value: "close") }
        let status = HTTPResponseStatus(statusCode: code, reasonPhrase: response.status.reasonPhrase)
        context.write(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: version, status: status, headers: headers))), promise: nil)
        if bodyAllowed, !isHead, response.body.buffer.readableBytes > 0 {
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(response.body.buffer))), promise: nil)
        }
        let done = context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)))
        if closeNow { done.whenComplete { _ in context.close(promise: nil) } }
        return done
    }

    func channelInactive(context: ChannelHandlerContext) {
        if Self.trace, head != nil { print("HTTP connection closed mid-request after \(traceReads) reads, \(traceBytes) bytes") }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // The log has no paths or tokens. This is for finding why a connection ended, so it prints only when asked.
        if Self.trace { print("HTTP connection error after \(traceReads) reads, \(traceBytes) bytes: \(error)") }
        // A refused upgrade (no token, rate limit, too many sockets) is reported here, and the same request then reaches the router, which
        // answers it with 401 or 429. Closing now would drop that answer.
        if error is NIOWebSocketUpgradeError { return }
        context.close(promise: nil)
    }
}
