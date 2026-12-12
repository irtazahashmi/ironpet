import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

// Server: GET /ping answers "pong". A WebSocket upgrade on any path echoes each text frame as "echo <text>".
final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let head) = unwrapInboundIn(data) else { return }
        let body = head.uri == "/ping" ? "pong" : "not found"
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: String(body.utf8.count))
        headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: head.uri == "/ping" ? .ok : .notFound, headers: headers))), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in context.close(promise: nil) }
    }
}

final class EchoHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.opcode == .text else { return }
        var input = frame.unmaskedData
        let text = input.readString(length: input.readableBytes) ?? ""
        var out = context.channel.allocator.buffer(capacity: text.utf8.count + 5)
        out.writeString("echo \(text)")
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: out)), promise: nil)
    }
}

// A hang is a failure: end after 40 seconds.
Thread.detachNewThread { Thread.sleep(forTimeInterval: 40); print("PROBE2 timeout"); exit(1) }

let group = MultiThreadedEventLoopGroup.singleton

let upgrader = NIOWebSocketServerUpgrader(
    shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
    upgradePipelineHandler: { channel, _ in channel.pipeline.addHandler(EchoHandler()) })

let server = try await ServerBootstrap(group: group)
    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { channel in
        let handler = HTTPHandler()
        let config: NIOHTTPServerUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { context in
            context.pipeline.removeHandler(handler, promise: nil)
        })
        return channel.pipeline.configureHTTPServerPipeline(withServerUpgrade: config).flatMap {
            channel.pipeline.addHandler(handler)
        }
    }
    .bind(host: "127.0.0.1", port: 0).get()
let port = server.localAddress!.port!
print("PROBE2 listening \(port)")

// Client 1: one HTTP request, over a raw NIO connection.
final class ResponseCollector: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    let promise: EventLoopPromise<String>
    var body = ""
    var status = 0
    init(_ promise: EventLoopPromise<String>) { self.promise = promise }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): status = Int(head.status.code)
        case .body(var buffer): body += buffer.readString(length: buffer.readableBytes) ?? ""
        case .end: promise.succeed("\(status) \(body)")
        }
    }
}

let httpDone = group.next().makePromise(of: String.self)
let httpChannel = try await ClientBootstrap(group: group)
    .channelInitializer { channel in
        channel.pipeline.addHTTPClientHandlers().flatMap { channel.pipeline.addHandler(ResponseCollector(httpDone)) }
    }
    .connect(host: "127.0.0.1", port: port).get()
var requestHead = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/ping")
requestHead.headers.add(name: "Host", value: "127.0.0.1")
requestHead.headers.add(name: "Connection", value: "close")
httpChannel.write(HTTPClientRequestPart.head(requestHead), promise: nil)
try await httpChannel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
print("PROBE2 http \(try await httpDone.futureResult.get())")

// Client 2: a WebSocket upgrade and one echo.
final class ClientEcho: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let promise: EventLoopPromise<String>
    init(_ promise: EventLoopPromise<String>) { self.promise = promise }
    func handlerAdded(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 2)
        buffer.writeString("hi")
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: buffer)), promise: nil)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.opcode == .text else { return }
        var input = frame.unmaskedData
        promise.succeed(input.readString(length: input.readableBytes) ?? "")
    }
}

let wsDone = group.next().makePromise(of: String.self)
let clientUpgrader = NIOWebSocketClientUpgrader(requestKey: "dGhlIHNhbXBsZSBub25jZQ==", upgradePipelineHandler: { channel, _ in
    channel.pipeline.addHandler(ClientEcho(wsDone))
})
let wsChannel = try await ClientBootstrap(group: group)
    .channelInitializer { channel in
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/echo")
        head.headers.add(name: "Host", value: "127.0.0.1")
        let config: NIOHTTPClientUpgradeConfiguration = (upgraders: [clientUpgrader], completionHandler: { _ in })
        return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: config).flatMap {
            channel.pipeline.addHandler(UpgradeRequestSender(head))
        }
    }
    .connect(host: "127.0.0.1", port: port).get()
_ = wsChannel
print("PROBE2 ws \(try await wsDone.futureResult.get())")
print("PROBE2 OK")
exit(0)

final class UpgradeRequestSender: ChannelInboundHandler {
    typealias InboundIn = NIOAny
    let head: HTTPRequestHead
    init(_ head: HTTPRequestHead) { self.head = head }
    func channelActive(context: ChannelHandlerContext) {
        context.write(NIOAny(HTTPClientRequestPart.head(head)), promise: nil)
        context.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)), promise: nil)
        context.fireChannelActive()
    }
}
