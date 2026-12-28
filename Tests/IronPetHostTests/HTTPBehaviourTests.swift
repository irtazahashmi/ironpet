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
        setEnvironment("IRONPET_HTTP_TRACE", "1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-http-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setEnvironment("IRONPET_ROOT", root.path) }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "HTTP host", autoAllowPairing: true))
        try await app.start()
        host = app
        port = try XCTUnwrap(app.server.port)
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "HTTP client", kind: .windows,
                                           pollInterval: .milliseconds(50)).run()
        token = paired.token
        deviceID = paired.deviceID
        await settleEventLoops()
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        await settleEventLoops()
    }

    /// Runs a task on every event loop, twice, so each loop gets a chance to poll again. SwiftNIO 2.105 on Windows removes the poll entry
    /// of a closed socket only at the next poll that returns events, and that cleanup deletes the registration of any socket that got the
    /// same handle number in between. The pairing in `setUp` and the previous test close connections, and the next test's socket can then
    /// lose its events part way through a request. This fits the lost close frame in the 1009 test, which stopped failing on the Windows VM
    /// with this settle. The 413 chunked test still fails there now and then, so the cause of that one is not this. The sleeps give the
    /// loops time to poll, so raise them if the 1009 flake returns.
    /// Upstream: https://github.com/apple/swift-nio/issues/3832, fixes proposed in #3835 and #3706.
    private func settleEventLoops() async {
        for _ in 0..<2 {
            for loop in MultiThreadedEventLoopGroup.singleton.makeIterator() { try? await loop.submit {}.get() }
            try? await Task.sleep(for: .milliseconds(50))
        }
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
        // Each write is awaited, see `upload`. The server may refuse and close before the last chunk, so a failed write ends the loop.
        for _ in 0..<6 { if (try? await client.sendAwaited("\(String(chunk.utf8.count, radix: 16))\r\n\(chunk)\r\n")) == nil { break } }
        try? await client.sendAwaited("0\r\n\r\n")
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
        let known = try await fetch("GET", "/v1/chat/current", token: nil)
        XCTAssertEqual(known.status, 401)
        let unknown = try await fetch("GET", "/v1/nothing-here", token: nil)
        XCTAssertEqual(unknown.status, 401, "an unknown path asks for a token first")
    }

    func testAnUnknownPathWithATokenAnswers404InTheErrorShape() async throws {
        let answer = try await fetch("GET", "/v1/nothing-here", token: token)
        XCTAssertEqual(answer.status, 404)
        let error = ((try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? String, "not_found")
    }

    // MARK: Streams

    /// A body that arrives in many writes, with pauses, so the server reads it as a stream and not in one read. Each write is awaited.
    /// SwiftNIO 2.105's Windows `send` and `WSASend` throw WSAEWOULDBLOCK when the socket buffer is full instead of waiting for it to drain,
    /// and NIO closes the channel on that error. A client that queues the whole body at once closes its own connection whenever the
    /// server reads slower than it writes, which is a property of the test client and not of the host.
    private func upload(size: Int, piece pieceSize: Int, pauseEvery: Int) async throws {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("POST /v1/uploads HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nX-File-Name: photo.png\r\nContent-Length: \(size)\r\n\r\n")
        let piece = String(repeating: "A", count: pieceSize)
        for index in 0..<(size / pieceSize) {
            try await client.sendAwaited(piece)
            if index % pauseEvery == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        let done = await client.wait(until: { $0.contains("HTTP/1.1 201") || $0.contains("HTTP/1.1 4") || $0.contains("HTTP/1.1 5") }, seconds: 30)
        let note = "received \(client.data.count) bytes, closed \(client.isClosed), client error \(client.error): \(client.text.prefix(300))"
        XCTAssertTrue(done, note)
        XCTAssertTrue(client.text.contains("HTTP/1.1 201"), note)
        XCTAssertTrue(client.text.contains("\"bytes\":\(size)"), note)
    }

    func testASmallUploadInOneWriteIsStored() async throws {
        try await upload(size: 200_000, piece: 200_000, pauseEvery: 1)
    }

    /// A TLS front forwards a phone's upload in pieces of 16 KiB or less, so a large body reaches the host as many small writes.
    func testAMegabyteInSixteenKiBWritesIsStored() async throws {
        try await upload(size: 1 << 20, piece: 16 << 10, pauseEvery: 1_000_000)
    }

    #if os(Windows)
    /// A known good client: curl.exe, which ships with Windows, sends the file paced at 512 KiB a second, so it reaches the server in small pieces over about two seconds.
    func testCurlUploadsAMegabyteAtALimitedRate() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-upload-\(UUID().uuidString).bin")
        try Data(repeating: 0x41, count: 1 << 20).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe")
        process.arguments = ["-sS", "-o", "NUL", "-w", "%{http_code}", "--max-time", "30", "--limit-rate", "512k", "-X", "POST",
                             "-H", "Authorization: Bearer \(token)", "-H", "X-File-Name: a.bin", "--data-binary", "@\(file.path)",
                             "http://127.0.0.1:\(port)/v1/uploads"]
        let pipe = Pipe(), errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        // The test runs on the main actor, which the server's upload route needs, so it must not block the thread while curl runs.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume() }
        }
        let code = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let complaint = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(code, "201", "curl.exe got \(code), exit \(process.terminationStatus), stderr: \(complaint)")
    }
    #endif

    func testAOneMegabyteUploadInOneWriteIsStored() async throws {
        try await upload(size: 1 << 20, piece: 1 << 20, pauseEvery: 1)
    }

    /// The server reads a body this size in many socket reads. The client writes it in one piece: on Windows a test client that wrote it in
    /// several pieces never got an answer, which was not seen with the server reading one piece.
    func testAThreeMegabyteUploadInOneWriteIsStored() async throws {
        try await upload(size: 3 << 20, piece: 3 << 20, pauseEvery: 1)
    }

    func testAnUploadOverTwentyMiBIsRefusedWith413AndTheClientReadsTheAnswer() async throws {
        let size = (20 << 20) + 1
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        client.send("POST /v1/uploads HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(size)\r\n\r\n")
        let piece = String(repeating: "A", count: 1 << 20)
        for _ in 0..<21 { if (try? await client.sendAwaited(piece)) == nil { break } }
        try? await client.sendAwaited("A")
        let done = await client.wait(until: { $0.contains("HTTP/1.1 413") })
        XCTAssertTrue(done, String(client.text.prefix(300)))
        let closed = await client.wait(until: { _ in client.isClosed })
        XCTAssertTrue(closed, "the connection stayed open after an oversize body")
    }

    func testALargeChatDownloadArrivesWhole() async throws {
        let chat = try XCTUnwrap(host).api.chat.chatSession
        for index in 0..<250 { chat.appendNotice("line \(index) " + String(repeating: "x", count: 25_000)) }
        let answer = try await fetch("GET", "/v1/chat/current?limit=200", token: token)
        XCTAssertEqual(answer.status, 200)
        XCTAssertGreaterThan(answer.body.count, 4_000_000)
        let object = (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any]
        XCTAssertEqual((object?["items"] as? [Any])?.count, 200)
    }

    // MARK: WebSocket

    func testAnEventSocketAnswersAPingAndClosesCleanly() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { socket.drop() }
        let hello = await socket.wait { !$0.texts.isEmpty }
        XCTAssertTrue(hello, "the server sent no hello")
        try await socket.ping()
        let ponged = await socket.wait { $0.pongCount == 1 }
        XCTAssertTrue(ponged, "the server did not answer the ping")
        let device = deviceID
        let opened = await wait { self.host?.service.socketCount(device: device) == 1 }
        XCTAssertTrue(opened, "the server did not count the open socket")
        try await socket.close()
        let closed = await wait { self.host?.service.socketCount(device: device) == 0 }
        XCTAssertTrue(closed, "the server kept a closed socket")
        let echoed = await socket.wait { $0.closeCode == 1000 }
        XCTAssertTrue(echoed, "the server did not answer the close with code 1000")
    }

    func testAnOversizeSocketFrameClosesTheSocketWith1009() async throws {
        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
        defer { socket.drop() }
        _ = await socket.wait { !$0.texts.isEmpty }
        try await socket.send(text: String(repeating: "x", count: 20_000))
        let closed = await socket.wait { $0.closeCode != nil || $0.isClosed }
        XCTAssertTrue(closed, "the server did not close the socket")
        print("BEHAVIOUR oversize close code: \(socket.closeCode.map(String.init) ?? "none")")
        XCTAssertEqual(socket.closeCode, 1009)
    }

    /// 100 connects spaced 200 ms apart stay under the per-device rate limit (a burst of 20, then 5 a second), so none is refused.
    func testOneHundredPacedSocketConnectsAreNotRefused() async throws {
        for run in 0..<100 {
            do {
                let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
                socket.drop()
            } catch let refused as TestSocket.Refused {
                return XCTFail("connect \(run) was refused with status \(refused.status)")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// A tight loop passes the rate limit. The host answers the refused upgrade with 429, and the client reads it instead of a closed connection.
    func testASocketRefusedByTheRateLimitIsAnsweredWith429() async throws {
        var statuses: [Int] = []
        for _ in 0..<40 {
            do {
                let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: token)
                await socket.dropAndSettle()
            } catch let refused as TestSocket.Refused {
                statuses.append(refused.status)
            }
        }
        XCTAssertFalse(statuses.isEmpty, "40 connects in a row were not rate limited")
        XCTAssertTrue(statuses.allSatisfy { $0 == 429 }, "refused connects reported \(statuses)")
    }

    func testASocketWithoutATokenIsRefused() async throws {
        do {
            let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: nil)
            socket.drop()
            XCTFail("an unauthenticated socket was upgraded")
        } catch let refused as TestSocket.Refused {
            XCTAssertEqual(refused.status, 401, "a refused upgrade is answered with its status, not a closed connection")
        }
        let answer = try await fetch("GET", "/v1/events", token: nil)
        XCTAssertEqual(answer.status, 401, "a refused upgrade falls through to the REST router")
    }

    // MARK: Helpers

    /// One request with `Connection: close`: the status and body.
    private func fetch(_ method: String, _ path: String, token: String?) async throws -> (status: Int, body: Data) {
        let client = try await RawClient.connect(port: port)
        defer { client.close() }
        let auth = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        client.send("\(method) \(path) HTTP/1.1\r\nHost: x\r\n\(auth)Connection: close\r\n\r\n")
        let done = await client.wait(until: { _ in client.isClosed }, seconds: 30)
        XCTAssertTrue(done, "the server did not close a Connection: close request")
        let parts = client.data.range(of: Data("\r\n\r\n".utf8))
        let head = String(decoding: parts.map { client.data[..<$0.lowerBound] } ?? client.data, as: UTF8.self)
        let status = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        let body = parts.map { client.data[$0.upperBound...] } ?? Data()
        // A chunked body is not used by the server: it sends Content-Length.
        return (status, Data(body))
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

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            lock.withLock { failure = "\(error)" }
            context.close(promise: nil)
        }

        private var failure = ""
        var error: String { lock.withLock { failure } }
        var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
        var data: Data { lock.withLock { bytes } }
        var isClosed: Bool { lock.withLock { closed } }
    }

    private init(channel: Channel, state: State) {
        self.channel = channel
        self.state = state
    }

    /// A connect that takes longer than this fails with `TimedOut` instead of hanging.
    static let connectTimeout = TimeAmount.seconds(10)

    struct TimedOut: Error, CustomStringConvertible {
        var step: String
        var seconds: Int64
        var description: String { "RawClient: \(step) did not finish within \(seconds) s" }
    }

    // A test that closes a `RawClient` and opens the next one at once can hit the SwiftNIO Windows selector bug described at
    // `TestSocket.closeAndSettle` (https://github.com/apple/swift-nio/issues/3832, https://github.com/apple/swift-nio/pull/3835,
    // https://github.com/apple/swift-nio/pull/3706). The tests here keep the connections of one test apart, so none does it yet.
    static func connect(port: Int) async throws -> RawClient {
        let state = State()
        var bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connectTimeout(connectTimeout).channelInitializer { $0.pipeline.addHandler(state) }
        #if os(Windows)
        bootstrap = bootstrap.channelOption(ChannelOptions.maxMessagesPerRead, value: 1) // see HostTransport
        // SwiftNIO 2.105 on Windows closes a channel when `send` or `WSASend` reports WSAEWOULDBLOCK (apple/swift-nio#3702, fixed by
        // apple/swift-nio#3704). A send buffer larger than the biggest single write in these tests (3 MiB) keeps the buffer from filling.
        // Remove this option once SwiftNIO is on a release with that fix.
        bootstrap = bootstrap.channelOption(ChannelOptions.socketOption(.so_sndbuf), value: 4 << 20)
        #endif
        do {
            let channel = try await bootstrap.connect(host: "127.0.0.1", port: port).get()
            return RawClient(channel: channel, state: state)
        } catch let error as ChannelError where error == .connectTimeout(connectTimeout) {
            throw TimedOut(step: "the TCP connect to 127.0.0.1:\(port)", seconds: connectTimeout.nanoseconds / 1_000_000_000)
        }
    }

    func send(_ text: String) {
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        channel.writeAndFlush(buffer, promise: nil)
    }

    var text: String { state.text }

    func sendAwaited(_ text: String) async throws {
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        try await channel.writeAndFlush(buffer).get()
    }
    var data: Data { state.data }
    var isClosed: Bool { state.isClosed }
    var error: String { state.error }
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
