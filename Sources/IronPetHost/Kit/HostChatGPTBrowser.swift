import Foundation
import IronPetCore
import NIOCore
import NIOPosix

/// The browser half of "Sign in with ChatGPT" on the host. It listens on 127.0.0.1 port 1455 (the only redirect OpenAI accepts) for the
/// one request to `/auth/callback`, answers a "close this tab" page and hands the callback address to the sign-in. It opens no browser:
/// the route that started the sign-in answers the address to open, and the desktop app opens it. The listener closes after the first
/// matching request, on cancel, and after `timeout` seconds.
nonisolated final class HostChatGPTBrowser: @unchecked Sendable { // The fields are touched only under `lock`.
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    private let lock = NSLock()
    private let timeout: TimeInterval
    private let port: Int
    private var channel: Channel?
    private var outcome: Result<URL, Error>?
    private var waiting: CheckedContinuation<URL, Error>?

    init(port: Int = Int(ChatGPTOAuth.redirectPort), timeout: TimeInterval = 300) {
        self.port = port
        self.timeout = timeout
    }

    /// The pair `ChatGPTAccount.signIn` takes. Each call to this makes a flow of its own.
    static func browser() -> ChatGPTAccount.Browser {
        let flow = HostChatGPTBrowser()
        return ChatGPTAccount.Browser(redirect: { try await flow.start() }, authorize: { _ in try await flow.result() })
    }

    /// Starts listening and answers the redirect address to register. Throws a plain sentence when the port is taken.
    func start() async throws -> String {
        let group = MultiThreadedEventLoopGroup.singleton
        let bound: Channel
        do {
            bound = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { [self] channel in channel.pipeline.addHandler(Handler(owner: self)) }
                .bind(host: "127.0.0.1", port: port)
                .get()
        } catch {
            throw Failure(errorDescription: "Port \(port) is in use on this computer, so the ChatGPT sign-in cannot listen for OpenAI's answer. Close the program that uses it and try again.")
        }
        lock.withLock { channel = bound }
        group.next().scheduleTask(in: .seconds(Int64(timeout))) { [self] in
            finish(.failure(Failure(errorDescription: "The ChatGPT sign-in was not finished in time.")))
        }
        return ChatGPTOAuth.redirectURI
    }

    /// Waits for the redirect. A cancelled sign-in closes the listener at once.
    func result() async throws -> URL {
        try await withTaskCancellationHandler {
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
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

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
        typealias OutboundOut = ByteBuffer

        private let owner: HostChatGPTBrowser
        private var answered = false

        init(owner: HostChatGPTBrowser) {
            self.owner = owner
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !answered else { return }
            var buffer = unwrapInboundIn(data)
            let text = buffer.readString(length: min(buffer.readableBytes, 8192)) ?? ""
            guard let line = text.components(separatedBy: "\r\n").first else { return reply(context, "404 Not Found", "") }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix(ChatGPTOAuth.callbackPath),
                  let url = URL(string: "http://localhost:\(owner.port)\(parts[1])") else {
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
    }
}
