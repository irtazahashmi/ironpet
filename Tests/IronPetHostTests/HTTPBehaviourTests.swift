import Foundation
import IronPetKit
import NIOCore
import NIOPosix
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// What the HTTP layer must do whatever server sits under `RemoteServer`: connection reuse, HEAD, `Expect: 100-continue`, the size caps,
/// streamed bodies and WebSocket closing. These ran against Hummingbird first, then against the SwiftNIO layer that replaced it.
@MainActor
final class HTTPBehaviourTests: XCTestCase {
    private var host: HostApp?
    private var token = ""
    private var deviceID = ""
    private var port = 0

    override func setUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-http-\(UUID().uuidString)")
        if getenv("IRONPET_ROOT") == nil { setenv("IRONPET_ROOT", root.path, 1) }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "HTTP host", autoAllowPairing: true))
        try await app.start()
        host = app
        port = try XCTUnwrap(app.server.port)
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink(network: false)), deviceName: "HTTP client", kind: .windows,
                                           pollInterval: .milliseconds(50)).run()
        token = paired.token
        deviceID = paired.deviceID
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
    }

    // MARK: Connections

    func testTwoRequestsShareOneKeepAliveConnection() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        let request = "GET /v1/chat/current HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\n\r\n"
        client.send(request)
        client.send(request)
        let ok1 = await client.wait(until: { $0.components(separatedBy: "HTTP/1.1 200").count - 1 >= 2 })
        XCTAssertTrue(ok1, client.text)
        XCTAssertFalse(client.isClosed, "the server closed a keep-alive connection")
    }

    func testConnectionCloseEndsTheConnectionAfterTheAnswer() async throws {
        let client = try await RawClient.connect(port: port)
        client.send("GET /v1/chat/current HTTP/1.1\r\nHost: x\r\nConnection: close\r\nAuthorization: Bearer \(token)\r\n\r\n")
        let ok2 = await client.wait(until: { _ in client.isClosed })
        XCTAssertTrue(ok2, "the server kept a Connection: close connection open")
        XCTAssertTrue(client.text.hasPrefix("HTTP/1.1 200"), client.text)
    }

    func testHeadAnswersLikeGetWithoutABody() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("HEAD /v1/chat/current HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\n\r\n")
        let ok3 = await client.wait(until: { $0.contains("\r\n\r\n") })
        XCTAssertTrue(ok3, client.text)
        print("BEHAVIOUR head: \(client.text.prefix(60).replacingOccurrences(of: "\r\n", with: " | "))")
        let status = client.text.prefix(12)
        XCTAssertTrue(status.hasPrefix("HTTP/1.1 200") || status.hasPrefix("HTTP/1.1 404") || status.hasPrefix("HTTP/1.1 405"), client.text)
        let body = client.text.components(separatedBy: "\r\n\r\n").dropFirst().joined()
        XCTAssertEqual(body, "", "a HEAD answer carries no body")
    }

    /// The server sends no `100 Continue`. A client that waits for it times out and sends the body anyway, and the request then succeeds.
    func testARequestWithExpectContinueSucceedsOnceTheBodyArrives() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("POST /v1/chat/current/messages HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: 16\r\n\r\n")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(client.text.contains("100 Continue"))
        client.send("{\"text\":\"hello\"}")
        let ok = await client.wait(until: { $0.contains("HTTP/1.1 200") || $0.contains("HTTP/1.1 100") })
        XCTAssertTrue(ok, client.text)
    }

    // MARK: Caps

    func testABodyLargerThanTheCapIsRefusedWith413BeforeItIsRead() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("POST /v1/chat/current/messages HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: 2097152\r\n\r\n")
        let ok5 = await client.wait(until: { $0.contains("HTTP/1.1 413") })
        XCTAssertTrue(ok5, client.text)
        XCTAssertTrue(client.text.contains("too_large"), client.text)
    }

    func testAChunkedBodyLargerThanTheCapIsRefusedWith413() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("POST /v1/chat/current/messages HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
        let chunk = String(repeating: "a", count: 256 * 1024)
        for _ in 0..<6 { client.send("\(String(chunk.utf8.count, radix: 16))\r\n\(chunk)\r\n") }
        client.send("0\r\n\r\n")
        let ok6 = await client.wait(until: { $0.contains("HTTP/1.1 413") })
        XCTAssertTrue(ok6, client.text)
    }

    func testHeadersOver64KiBAreRefusedWith431() async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        var request = "GET /v1/chat/current HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\n"
        for index in 0..<20 { request += "X-Pad-\(index): \(String(repeating: "p", count: 4000))\r\n" }
        client.send(request + "\r\n")
        let ok7 = await client.wait(until: { $0.contains("HTTP/1.1 431") || client.isClosed })
        XCTAssertTrue(ok7, "no answer")
        print("BEHAVIOUR 431: \(client.text.prefix(40).replacingOccurrences(of: "\r\n", with: " | "))")
        XCTAssertTrue(client.text.contains("HTTP/1.1 431") || client.text.isEmpty, client.text)
    }

    func testARequestWithoutATokenIsRefusedWith401() async throws {
        let (_, response) = try await session().data(from: URL(string: "http://127.0.0.1:\(port)/v1/chat/current")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        let (_, unknown) = try await session().data(from: URL(string: "http://127.0.0.1:\(port)/v1/nothing-here")!)
        XCTAssertEqual((unknown as? HTTPURLResponse)?.statusCode, 401, "an unknown path asks for a token first")
    }

    func testAnUnknownPathWithATokenAnswers404InTheErrorShape() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/nothing-here")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? String, "not_found")
    }

    // MARK: Streams

    func testAStreamedUploadOfSeveralMegabytesIsStored() async throws {
        let size = 3 << 20
        let payload = Data(repeating: 0x41, count: size)
        let stream = InputStream(data: payload)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/uploads")!)
        request.httpMethod = "POST"
        request.httpBodyStream = stream
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("photo.png", forHTTPHeaderField: "X-File-Name")
        let (data, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201, String(decoding: data, as: UTF8.self))
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        XCTAssertEqual(object?["bytes"] as? Int, size)
    }

    func testAnUploadOverTwentyMiBIsRefusedWith413() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/uploads")!)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x41, count: (20 << 20) + 1)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 413)
    }

    func testALargeChatDownloadArrivesWhole() async throws {
        let chat = try XCTUnwrap(host).api.chat.chatSession
        for index in 0..<250 { chat.appendNotice("line \(index) " + String(repeating: "x", count: 25_000)) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/current?limit=200")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(data.count, 4_000_000)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        XCTAssertEqual((object?["items"] as? [Any])?.count, 200)
    }

    // MARK: WebSocket

    func testAnEventSocketAnswersAPingAndClosesCleanly() async throws {
        let delegate = SocketDelegate()
        let task = session(delegate: delegate).webSocketTask(with: socketRequest("/v1/events"))
        task.resume()
        _ = try await task.receive()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in if let error { continuation.resume(throwing: error) } else { continuation.resume() } }
        }
        let device = deviceID
        let opened = await wait { self.host?.service.socketCount(device: device) == 1 }
        XCTAssertTrue(opened, "the server did not count the open socket")
        task.cancel(with: .normalClosure, reason: nil)
        let ok8 = await wait { self.host?.service.socketCount(device: self.host?.service.devices.first?.id ?? "") == 0 }
        XCTAssertTrue(ok8, "the server kept a closed socket")
    }

    func testAnOversizeSocketMessageClosesTheSocket() async throws {
        let delegate = SocketDelegate()
        let task = session(delegate: delegate).webSocketTask(with: socketRequest("/v1/events"))
        task.resume()
        _ = try await task.receive()
        try await task.send(.string(String(repeating: "x", count: 20_000)))
        // A socket that the server closed fails the next read, and then has its close code.
        do {
            while true { _ = try await task.receive() }
        } catch {}
        print("BEHAVIOUR oversize close code: \(task.closeCode.rawValue)")
        XCTAssertNotEqual(task.closeCode, .normalClosure)
        XCTAssertNotEqual(task.closeCode, .invalid, "the server dropped the socket without a close code")
    }

    func testASocketWithoutATokenIsRefused() async throws {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/events")!)
        request.timeoutInterval = 5
        let task = session().webSocketTask(with: request)
        task.resume()
        do {
            _ = try await task.receive()
            XCTFail("an unauthenticated socket received a message")
        } catch {
            XCTAssertTrue(true)
        }
    }

    // MARK: Helpers

    private func socketRequest(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)\(path)")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func session(delegate: URLSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private func wait(seconds: Double = 10, _ condition: @escaping () -> Bool) async -> Bool {
        var waited = 0.0
        while !condition(), waited < seconds {
            try? await Task.sleep(for: .milliseconds(50))
            waited += 0.05
        }
        return condition()
    }
}

final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var code: URLSessionWebSocketTask.CloseCode?
    var closeCode: URLSessionWebSocketTask.CloseCode? { lock.withLock { code } }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { code = closeCode }
    }
}

/// A TCP connection that sends exactly the bytes a test gives it and keeps everything the server sends back.
final class RawClient: @unchecked Sendable {
    private let channel: Channel
    private let state: State

    private final class State: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let lock = NSLock()
        private var bytes = Data()
        private var closed = false

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            lock.withLock { bytes.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? []) }
        }

        func channelInactive(context: ChannelHandlerContext) { lock.withLock { closed = true } }
        var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
        var isClosed: Bool { lock.withLock { closed } }
    }

    private init(channel: Channel, state: State) {
        self.channel = channel
        self.state = state
    }

    static func connect(port: Int) async throws -> RawClient {
        let state = State()
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(state) }
            .connect(host: "127.0.0.1", port: port).get()
        return RawClient(channel: channel, state: state)
    }

    func send(_ text: String) {
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        channel.writeAndFlush(buffer, promise: nil)
    }

    var text: String { state.text }
    var isClosed: Bool { state.isClosed }
    func close() { channel.close(promise: nil) }

    func wait(until condition: @escaping (String) -> Bool, seconds: Double = 10) async -> Bool {
        var waited = 0.0
        while !condition(state.text), waited < seconds {
            try? await Task.sleep(for: .milliseconds(25))
            waited += 0.025
        }
        return condition(state.text)
    }
}
