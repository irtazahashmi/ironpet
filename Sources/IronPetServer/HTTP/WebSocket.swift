import Foundation
import NIOCore
import NIOPosix
import NIOWebSocket

enum WebSocketMessage: Sendable {
    case text(String)
    case binary(ByteBuffer)
}

struct WebSocketContext: Sendable {
    let request: Request
}

/// The frames a device sent, joined into whole messages.
final class WebSocketInbound: @unchecked Sendable {
    fileprivate let stream: AsyncThrowingStream<WebSocketMessage, Error>
    fileprivate let continuation: AsyncThrowingStream<WebSocketMessage, Error>.Continuation
    fileprivate weak var connection: WebSocketConnection?
    private let lock = NSLock()
    private var queuedMessages = 0
    private var queuedBytes = 0

    /// A device may have this many messages, or this many bytes, waiting for the handler. A device that is further ahead is closed
    /// with 1008, so a flood cannot grow memory without limit.
    static let maxQueuedMessages = 256
    static let maxQueuedBytes = 4 << 20

    /// Queues a message. False when the queue is over its bound, and the message is dropped.
    func enqueue(_ message: WebSocketMessage) -> Bool {
        let size = Self.size(of: message)
        let accepted: Bool = lock.withLock {
            guard queuedMessages < Self.maxQueuedMessages, queuedBytes + size <= Self.maxQueuedBytes else { return false }
            queuedMessages += 1
            queuedBytes += size
            return true
        }
        if accepted { continuation.yield(message) }
        return accepted
    }

    fileprivate func dequeued(_ message: WebSocketMessage) {
        let size = Self.size(of: message)
        lock.withLock {
            queuedMessages -= 1
            queuedBytes -= size
        }
    }

    fileprivate static func size(of message: WebSocketMessage) -> Int {
        switch message {
        case .text(let text): return text.utf8.count
        case .binary(let buffer): return buffer.readableBytes
        }
    }

    init() {
        (stream, continuation) = AsyncThrowingStream<WebSocketMessage, Error>.makeStream()
    }

    /// The messages in order. A message over `maxSize` bytes closes the socket with code 1009 and ends the sequence.
    func messages(maxSize: Int) -> Messages { Messages(inbound: self, maxSize: maxSize) }

    struct Messages: AsyncSequence {
        typealias Element = WebSocketMessage
        let inbound: WebSocketInbound
        let maxSize: Int

        struct AsyncIterator: AsyncIteratorProtocol {
            var base: AsyncThrowingStream<WebSocketMessage, Error>.AsyncIterator
            let inbound: WebSocketInbound
            let maxSize: Int

            mutating func next() async throws -> WebSocketMessage? {
                guard let message = try await base.next() else { return nil }
                inbound.dequeued(message)
                let size = WebSocketInbound.size(of: message)
                if size > maxSize {
                    inbound.connection?.close(code: .messageTooLarge)
                    return nil
                }
                return message
            }
        }

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: inbound.stream.makeAsyncIterator(), inbound: inbound, maxSize: maxSize) }
    }
}

/// Writes messages to the device. A write to a closed socket throws.
struct WebSocketOutbound: Sendable {
    fileprivate let connection: WebSocketConnection

    func write(_ message: WebSocketMessage) async throws {
        try await connection.send(message)
    }

    /// Closes the socket with `code` once the close frame is written.
    func close(code: WebSocketErrorCode) { connection.close(code: code) }
}

/// One upgraded connection. It joins fragments, answers pings and closes, and pings the device every 20 seconds.
final class WebSocketConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    /// A message that arrives in fragments may total this much before the socket is closed.
    private static let maxAssembled = 1 << 20
    static let pingInterval: TimeAmount = .seconds(20)

    private let channel: Channel
    private let inbound = WebSocketInbound()
    private var fragments = ByteBuffer()
    private var fragmentIsText = false
    private var assembling = false
    private var closing = false
    private var pings: RepeatedTask?
    private var task: Task<Void, Never>?

    init(channel: Channel) {
        self.channel = channel
        inbound.connection = self
    }

    /// Starts `handler` for this socket. Call after the handler is in the pipeline.
    func run(context: WebSocketContext, handler: @escaping @Sendable (WebSocketInbound, WebSocketOutbound, WebSocketContext) async -> Void) {
        let outbound = WebSocketOutbound(connection: self)
        let inbound = inbound
        task = Task { [self] in
            await handler(inbound, outbound, context)
            close(code: .normalClosure)
        }
        pings = channel.eventLoop.scheduleRepeatedTask(initialDelay: Self.pingInterval, delay: Self.pingInterval) { [self] _ in
            sendControl(.ping, data: ByteBuffer())
        }
    }

    // MARK: Output

    func send(_ message: WebSocketMessage) async throws {
        var buffer: ByteBuffer
        let opcode: WebSocketOpcode
        switch message {
        case .text(let text):
            buffer = channel.allocator.buffer(capacity: text.utf8.count)
            buffer.writeString(text)
            opcode = .text
        case .binary(let data):
            buffer = data
            opcode = .binary
        }
        let frame = WebSocketFrame(fin: true, opcode: opcode, data: buffer)
        try await channel.writeAndFlush(frame).get()
    }

    private func sendControl(_ opcode: WebSocketOpcode, data: ByteBuffer) {
        channel.eventLoop.execute {
            guard self.channel.isActive else { return }
            self.channel.writeAndFlush(WebSocketFrame(fin: true, opcode: opcode, data: data), promise: nil)
        }
    }

    /// Sends a close frame with `code` and closes the connection once it is written. Does nothing the second time.
    func close(code: WebSocketErrorCode) {
        channel.eventLoop.execute {
            guard !self.closing else { return }
            self.closing = true
            self.pings?.cancel()
            guard self.channel.isActive else { return }
            var data = self.channel.allocator.buffer(capacity: 2)
            data.write(webSocketErrorCode: code)
            let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: data)
            self.channel.writeAndFlush(frame).whenComplete { _ in self.channel.close(promise: nil) }
        }
        inbound.continuation.finish()
    }

    // MARK: Input

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .ping:
            sendControl(.pong, data: frame.unmaskedData)
        case .pong:
            break
        case .connectionClose:
            // Echo the code the device sent, then close.
            var payload = frame.unmaskedData
            let code = payload.readWebSocketErrorCode() ?? .normalClosure
            close(code: code)
        case .text, .binary:
            if assembling { return close(code: .protocolError) }
            fragmentIsText = frame.opcode == .text
            fragments = frame.unmaskedData
            assembling = !frame.fin
            if frame.fin { deliver() }
        case .continuation:
            guard assembling else { return close(code: .protocolError) }
            var more = frame.unmaskedData
            fragments.writeBuffer(&more)
            if fragments.readableBytes > Self.maxAssembled { return close(code: .messageTooLarge) }
            if frame.fin {
                assembling = false
                deliver()
            }
        default:
            close(code: .protocolError)
        }
    }

    private func deliver() {
        let buffer = fragments
        fragments = ByteBuffer()
        if fragmentIsText {
            guard let text = String(bytes: buffer.readableBytesView, encoding: .utf8) else {
                return close(code: .dataInconsistentWithMessage)
            }
            if !inbound.enqueue(.text(text)) { close(code: .policyViolation) }
        } else {
            if !inbound.enqueue(.binary(buffer)) { close(code: .policyViolation) }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        pings?.cancel()
        closing = true
        inbound.continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // A frame over the size limit, or one that is not valid, ends the socket. The protocol error handler before this one sent the close code.
        pings?.cancel()
        inbound.continuation.finish()
        context.close(promise: nil)
    }
}
