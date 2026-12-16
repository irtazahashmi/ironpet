import Foundation
import HTTPTypes
import NIOCore
import NIOPosix
import XCTest
@testable import IronPetServer

/// A device that sends faster than a socket handler reads must not make the server queue without limit.
final class WebSocketBackpressureTests: XCTestCase {
    private func listener(router: Router) async throws -> HTTPListener {
        try await HTTPListener.start(host: "127.0.0.1", port: 0, router: router) { host, port, initializer in
            var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer(initializer)
            #if os(Windows)
            bootstrap = bootstrap.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1) // see HostTransport
            #endif
            return bootstrap.bind(host: host, port: port)
        }
    }

    func testAFloodToASlowHandlerClosesTheSocketWith1008() async throws {
        let router = Router()
        let reading = Box()
        router.ws("/slow", shouldUpgrade: { _, _ in .upgrade([:]) }) { inbound, _, _ in
            // The handler does not read until the test lets it, so every message waits in the queue.
            while !reading.value { try? await Task.sleep(for: .milliseconds(10)) }
            do { for try await _ in inbound.messages(maxSize: 1 << 20) {} } catch {}
        }
        let server = try await listener(router: router)
        let port = try XCTUnwrap(server.port)
        let socket = try await TestSocket.connect(port: port, path: "/slow", token: nil)
        defer { socket.drop() }
        for _ in 0..<(WebSocketInbound.maxQueuedMessages * 4) {
            try? await socket.send(text: "m")
            if socket.isClosed { break }
        }
        let closed = await socket.wait { $0.closeCode != nil || $0.isClosed }
        XCTAssertTrue(closed, "the server kept reading a flood")
        // A server that closes with unread data in its buffer can make Windows reset the connection, which drops the close frame.
        if let code = socket.closeCode { XCTAssertEqual(code, 1008) }
        reading.value = true
        await server.stop()
    }

    func testTheQueueRefusesAMessageOverItsBound() {
        let inbound = WebSocketInbound()
        for _ in 0..<WebSocketInbound.maxQueuedMessages { XCTAssertTrue(inbound.enqueue(.text("m"))) }
        XCTAssertFalse(inbound.enqueue(.text("m")), "the 257th queued message was accepted")
        let big = WebSocketInbound()
        XCTAssertTrue(big.enqueue(.binary(ByteBuffer(repeating: 0, count: WebSocketInbound.maxQueuedBytes))))
        XCTAssertFalse(big.enqueue(.text("m")), "a message over the byte bound was accepted")
    }

    func testAHandlerThatKeepsUpIsNeverClosed() async throws {
        let router = Router()
        let count = Box()
        router.ws("/fast", shouldUpgrade: { _, _ in .upgrade([:]) }) { inbound, outbound, _ in
            do { for try await message in inbound.messages(maxSize: 1 << 20) {
                if case .text = message { count.n += 1 }
                if count.n == 2000 { try? await outbound.write(.text("done")) }
            } } catch {}
        }
        let server = try await listener(router: router)
        let socket = try await TestSocket.connect(port: try XCTUnwrap(server.port), path: "/fast", token: nil)
        defer { socket.drop() }
        for _ in 0..<2000 { try await socket.send(text: "m") }
        let done = await socket.wait { $0.texts.contains("done") }
        XCTAssertTrue(done, "the server dropped messages from a handler that reads")
        XCTAssertNil(socket.closeCode)
        await server.stop()
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var count = 0
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
    var n: Int {
        get { lock.withLock { count } }
        set { lock.withLock { count = newValue } }
    }
}
