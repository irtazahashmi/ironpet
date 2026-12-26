import Foundation
import IronPetCore
import NIOCore
import NIOPosix

/// The redirect half of a browser sign-in on the host, for Composio and for any MCP server. It listens on a free port of 127.0.0.1 for
/// the one redirect that the server's sign-in page makes, answers a "close this tab" page, and hands the address to the sign-in. Nothing but `GET /callback` is
/// accepted, and the listener closes after the first answer or after `timeout` seconds.
nonisolated final class HostComposioRedirect: ComposioRedirectListener, @unchecked Sendable { // The fields are touched only under `lock`.
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    private let lock = NSLock()
    private let timeout: TimeInterval
    private var channel: Channel?
    private var port = 0
    private var outcome: Result<URL, Error>?
    private var waiting: CheckedContinuation<URL, Error>?

    init(timeout: TimeInterval = 300) {
        self.timeout = timeout
    }

    func start() async throws -> String {
        let group = MultiThreadedEventLoopGroup.singleton
        let bound = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [self] channel in channel.pipeline.addHandler(Handler(owner: self)) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let number = bound.localAddress?.port ?? 0
        lock.withLock {
            channel = bound
            port = number
        }
        group.next().scheduleTask(in: .seconds(Int64(timeout))) { [self] in
            finish(.failure(Failure(errorDescription: "The sign-in was not finished in time.")))
        }
        return "http://127.0.0.1:\(number)/callback"
    }

    func result() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(with: outcome)
            } else {
                waiting = continuation
                lock.unlock()
            }
        }
    }

    func cancel() {
        finish(.failure(Failure(errorDescription: "The sign-in was cancelled.")))
    }

    fileprivate var listeningPort: Int { lock.withLock { port } }

    fileprivate func finish(_ result: Result<URL, Error>) {
        let (continuation, bound): (CheckedContinuation<URL, Error>?, Channel?) = lock.withLock {
            guard outcome == nil else { return (nil, nil) }
            outcome = result
            defer { waiting = nil }
            return (waiting, channel)
        }
        bound?.close(promise: nil)
        continuation?.resume(with: result)
    }

    /// Reads the request line, answers it and closes the connection.
    nonisolated private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer

        private let owner: HostComposioRedirect
        private var answered = false

        init(owner: HostComposioRedirect) {
            self.owner = owner
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !answered else { return }
            var buffer = unwrapInboundIn(data)
            let text = buffer.readString(length: min(buffer.readableBytes, 8192)) ?? ""
            guard let line = text.components(separatedBy: "\r\n").first else { return reply(context, "404 Not Found", "") }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix("/callback"),
                  let url = URL(string: "http://127.0.0.1:\(owner.listeningPort)\(parts[1])") else {
                return reply(context, "404 Not Found", "")
            }
            reply(context, "200 OK", "<!doctype html><meta charset=utf-8><title>IronPet</title><body style=\"font-family:sans-serif;padding:3em\"><h3>You can close this tab.</h3>Return to IronPet.")
            owner.finish(.success(url))
        }

        private func reply(_ context: ChannelHandlerContext, _ status: String, _ body: String) {
            answered = true
            let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            var out = context.channel.allocator.buffer(capacity: head.utf8.count + body.utf8.count)
            out.writeString(head + body)
            context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in context.close(promise: nil) }
        }

        typealias OutboundOut = ByteBuffer
    }
}
