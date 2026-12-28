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
        private var bytes = Data()

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            switch frame.opcode {
            case .text:
                var data = frame.unmaskedData
                let text = data.readString(length: data.readableBytes) ?? ""
                lock.withLock { messages.append(text) }
            case .binary:
                var data = frame.unmaskedData
                let chunk = data.readBytes(length: data.readableBytes) ?? []
                lock.withLock { bytes.append(contentsOf: chunk) }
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
        var binary: Data { lock.withLock { bytes } }
    }

    private init(channel: Channel, state: Reader) {
        self.channel = channel
        self.state = state
    }

    /// How long a connect and the answer to the upgrade request may take. A server that accepts and never answers fails the test with
    /// `TimedOut` after `upgradeTimeout`, where it used to hang until the test runner's own limit.
    static let connectTimeout = TimeAmount.seconds(10)
    static let upgradeTimeout = TimeAmount.seconds(10)

    /// A step that did not finish in time. The text names the path and the step, so a hung CI run says what it waited for.
    struct TimedOut: Error, CustomStringConvertible {
        var path: String
        var step: String
        var seconds: Int64
        var description: String { "TestSocket \(path): \(step) did not finish within \(seconds) s" }
    }

    /// Connects to `path` and returns once the upgrade is done. Throws `Refused` when the server answers anything but 101 and `TimedOut`
    /// when the connect or the answer takes longer than the timeouts.
    static func connect(port: Int, path: String, token: String?, connectTimeout: TimeAmount = TestSocket.connectTimeout,
                        upgradeTimeout: TimeAmount = TestSocket.upgradeTimeout) async throws -> TestSocket {
        let group = MultiThreadedEventLoopGroup.singleton
        let reader = Reader()
        let upgraded = group.next().makePromise(of: Void.self)
        let upgrader = NIOWebSocketClientUpgrader(requestKey: "dGhlIHNhbXBsZSBub25jZQ==", upgradePipelineHandler: { channel, _ in
            channel.pipeline.addHandler(reader).map { upgraded.succeed(()) }
        })
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        head.headers.add(name: "Host", value: "127.0.0.1")
        if let token { head.headers.add(name: "Authorization", value: "Bearer \(token)") }
        var bootstrap = ClientBootstrap(group: group).connectTimeout(connectTimeout)
        #if os(Windows)
        bootstrap = bootstrap.channelOption(ChannelOptions.maxMessagesPerRead, value: 1) // see HostTransport
        #endif
        let channel: Channel
        do {
            channel = try await bootstrap.channelInitializer { channel in
                let sender = RequestSender(head, refused: upgraded)
                let configuration: NIOHTTPClientUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { context in
                    context.pipeline.removeHandler(sender, promise: nil)
                })
                return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: configuration).flatMap {
                    channel.pipeline.addHandler(sender)
                }
            }.connect(host: "127.0.0.1", port: port).get()
        } catch let error as ChannelError where error == .connectTimeout(connectTimeout) {
            throw TimedOut(path: path, step: "the TCP connect to 127.0.0.1:\(port)", seconds: connectTimeout.nanoseconds / 1_000_000_000)
        }
        let deadline = channel.eventLoop.scheduleTask(in: upgradeTimeout) {
            upgraded.fail(TimedOut(path: path, step: "the answer to the upgrade request", seconds: upgradeTimeout.nanoseconds / 1_000_000_000))
        }
        defer { deadline.cancel() }
        do { try await upgraded.futureResult.get() } catch {
            await closeAndSettle(channel)
            throw error
        }
        return TestSocket(channel: channel, state: reader)
    }

    /// Closes `channel` and waits until its event loop has run once more. SwiftNIO 2.105 on Windows removes the poll entry of a closed
    /// socket only at the next poll that returns events, and that cleanup deletes the registration of any socket that reused the handle
    /// number in between. A connect right after a close then never gets its events, and the loop spins on the stale entry. One loop round trip
    /// after the close runs that poll before the next socket exists. Upstream: https://github.com/apple/swift-nio/issues/3832, with fixes
    /// proposed in https://github.com/apple/swift-nio/pull/3835 and https://github.com/apple/swift-nio/pull/3706. The host has the same
    /// exposure, see `HostTransport`.
    static func closeAndSettle(_ channel: Channel) async {
        try? await channel.close().get()
        try? await channel.eventLoop.submit {}.get()
    }

    /// Closes the connection and waits for the settle round trip, for a test that opens the next socket right away.
    func dropAndSettle() async { await Self.closeAndSettle(channel) }

    /// Every binary frame the server sent, joined.
    var binary: Data { state.binary }

    func send(binary data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: buffer)).get()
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
