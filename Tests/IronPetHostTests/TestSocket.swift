import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// A WebSocket client for the tests, on plain SwiftNIO so it runs on every platform the host does. It keeps every text message and the
/// close code the server sent.
final class TestSocket: @unchecked Sendable {
    private let channel: Channel
    private let state: Reader

    final class Reader: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame
        private let lock = NSLock()
        private var messages: [String] = []
        private var code: UInt16?
        private var closed = false
        private var pongs = 0

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            switch frame.opcode {
            case .text:
                var data = frame.unmaskedData
                let text = data.readString(length: data.readableBytes) ?? ""
                lock.withLock { messages.append(text) }
            case .pong:
                lock.withLock { pongs += 1 }
            case .connectionClose:
                var data = frame.unmaskedData
                let value = data.readInteger(as: UInt16.self)
                lock.withLock { code = value }
            default: break
            }
        }

        func channelInactive(context: ChannelHandlerContext) { lock.withLock { closed = true } }
        var texts: [String] { lock.withLock { messages } }
        var closeCode: UInt16? { lock.withLock { code } }
        var isClosed: Bool { lock.withLock { closed } }
        var pongCount: Int { lock.withLock { pongs } }
    }

    private init(channel: Channel, state: Reader) {
        self.channel = channel
        self.state = state
    }

    /// Connects to `path` and returns once the upgrade is done. Throws when the server answers anything but 101.
    static func connect(port: Int, path: String, token: String?) async throws -> TestSocket {
        let group = MultiThreadedEventLoopGroup.singleton
        let reader = Reader()
        let upgraded = group.next().makePromise(of: Void.self)
        let upgrader = NIOWebSocketClientUpgrader(requestKey: "dGhlIHNhbXBsZSBub25jZQ==", upgradePipelineHandler: { channel, _ in
            channel.pipeline.addHandler(reader).map { upgraded.succeed(()) }
        })
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        head.headers.add(name: "Host", value: "127.0.0.1")
        if let token { head.headers.add(name: "Authorization", value: "Bearer \(token)") }
        var bootstrap = ClientBootstrap(group: group)
        #if os(Windows)
        bootstrap = bootstrap.channelOption(ChannelOptions.maxMessagesPerRead, value: 1) // see HostTransport
        #endif
        let channel = try await bootstrap.channelInitializer { channel in
            let sender = RequestSender(head, refused: upgraded)
            let configuration: NIOHTTPClientUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { context in
                context.pipeline.removeHandler(sender, promise: nil)
            })
            return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: configuration).flatMap {
                channel.pipeline.addHandler(sender)
            }
        }.connect(host: "127.0.0.1", port: port).get()
        do { try await upgraded.futureResult.get() } catch {
            channel.close(promise: nil)
            throw error
        }
        return TestSocket(channel: channel, state: reader)
    }

    func send(text: String) async throws {
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: buffer)).get()
    }

    /// Sends one message as a text frame followed by continuation frames of at most `frameSize` bytes, as a client must for a message
    /// longer than the listener's 16 KiB frame limit.
    func send(fragmentedText text: String, frameSize: Int = 16 << 10) async throws {
        let bytes = Array(text.utf8)
        var offset = 0
        var first = true
        repeat {
            let end = min(offset + frameSize, bytes.count)
            var buffer = channel.allocator.buffer(capacity: end - offset)
            buffer.writeBytes(bytes[offset..<end])
            let frame = WebSocketFrame(fin: end == bytes.count, opcode: first ? .text : .continuation, maskKey: .random(), data: buffer)
            try await channel.writeAndFlush(frame).get()
            first = false
            offset = end
        } while offset < bytes.count
    }

    func ping() async throws {
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .ping, maskKey: .random(), data: ByteBuffer(string: "p"))).get()
    }

    func close(code: WebSocketErrorCode = .normalClosure) async throws {
        var data = channel.allocator.buffer(capacity: 2)
        data.write(webSocketErrorCode: code)
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: data)).get()
    }

    var texts: [String] { state.texts }
    var closeCode: UInt16? { state.closeCode }
    var isClosed: Bool { state.isClosed }
    var pongCount: Int { state.pongCount }
    func drop() { channel.close(promise: nil) }

    /// Waits until `condition` holds, up to `seconds`.
    func wait(seconds: Double = 10, until condition: @escaping @Sendable (TestSocket) -> Bool) async -> Bool {
        var waited = 0.0
        while !condition(self), waited < seconds {
            try? await Task.sleep(for: .milliseconds(25))
            waited += 0.025
        }
        return condition(self)
    }

    private final class RequestSender: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
        typealias InboundIn = HTTPClientResponsePart
        typealias OutboundOut = HTTPClientRequestPart
        let head: HTTPRequestHead
        let refused: EventLoopPromise<Void>
        init(_ head: HTTPRequestHead, refused: EventLoopPromise<Void>) {
            self.head = head
            self.refused = refused
        }

        func channelActive(context: ChannelHandlerContext) {
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            context.fireChannelActive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            // The server answered with an ordinary response, so it did not upgrade.
            if case .head(let response) = unwrapInboundIn(data) { refused.fail(Refused(status: Int(response.status.code))) }
        }

        func channelInactive(context: ChannelHandlerContext) { refused.fail(Refused(status: 0)) }
    }

    struct Refused: Error { var status: Int }
}
