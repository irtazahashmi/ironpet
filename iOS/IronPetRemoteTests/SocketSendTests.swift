import XCTest
import IronPetKit
@testable import IronPetRemote

/// A socket that records what the phone writes and answers as a test script says.
final class FakeChatSocket: ChatSocket, @unchecked Sendable {
    enum Answer { case ack, closed, unavailable, refused(String), never }
    private let lock = NSLock()
    private var _sent: [(clientID: String, text: String)] = []
    private var _replies: [RemoteReplyRef?] = []
    private var _open: Bool
    var answer: Answer
    /// A message with one of these texts is refused, whatever `answer` says.
    var refuseTexts: Set<String> = []
    /// Runs when a message is written, before the answer. A test reads the model's state here to see what the phone had applied by then.
    var onSend: (@Sendable () async -> Void)?

    init(open: Bool = true, answer: Answer = .ack) { _open = open; self.answer = answer }

    var canSendChat: Bool { lock.lock(); defer { lock.unlock() }; return _open }
    func setOpen(_ open: Bool) { lock.lock(); _open = open; lock.unlock() }
    /// The reply quote of each message in `sent`.
    var replies: [RemoteReplyRef?] { lock.lock(); defer { lock.unlock() }; return _replies }
    var sent: [(clientID: String, text: String)] { lock.lock(); defer { lock.unlock() }; return _sent }
    /// The `spoken` flag of each message in `sent`.
    var spokenFlags: [Bool] { lock.lock(); defer { lock.unlock() }; return _spoken }
    private var _spoken: [Bool] = []

    /// The `voiceInput` flag of each message in `sent`.
    var voiceFlags: [Bool] { lock.lock(); defer { lock.unlock() }; return _voice }
    private var _voice: [Bool] = []

    func sendChat(clientID: String, text: String, reply: RemoteReplyRef?, spoken: Bool, voiceInput: Bool) async throws -> ChatAck {
        lock.lock(); _sent.append((clientID, text)); _replies.append(reply); _spoken.append(spoken); _voice.append(voiceInput); lock.unlock()
        await onSend?()
        if refuseTexts.contains(text) { throw SocketSendError.refused(code: "invalid", message: "the message is empty") }
        switch answer {
        case .ack: return ChatAck(clientID: clientID, outcome: "sent", itemID: nil, seq: 1)
        case .closed: throw SocketSendError.closed
        case .unavailable: throw SocketSendError.unavailable
        case .refused(let message): throw SocketSendError.refused(code: "invalid", message: message)
        case .never: try await Task.sleep(for: .seconds(60)); throw CancellationError()
        }
    }
}

/// S1, S3 and S4 of sending over the open socket: the socket carries the message when it can, and HTTPS does when it cannot, with the
/// same client id so the Mac never makes two messages.
@MainActor
final class SocketSendTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() { server.stop() }

    private func started(socket: FakeChatSocket?) async -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let model = ChatModel(client: client, events: events, onUnauthorized: {})
        model.socket = socket
        model.start()
        await poll { model.loaded && model.snapshot != nil }
        return model
    }

    private func poll(_ timeout: Double = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private var posts: [MockIronPetServer.Recorded] { server.requests.filter { $0.line == "POST /v1/chat/current/messages" } }

    // S1
    func testATypedMessageGoesOverTheSocketAndMakesNoHTTPSPost() async {
        let socket = FakeChatSocket()
        let model = await started(socket: socket)
        var hops: [String] = []
        PhoneHopLog.tap = { hops.append($0) }
        defer { PhoneHopLog.tap = nil }
        model.draft = "over the socket"
        await model.send()
        XCTAssertEqual(socket.sent.map(\.text), ["over the socket"])
        XCTAssertNotNil(socket.sent.first.flatMap { UUID(uuidString: $0.clientID) }, "the id is a UUID the phone made")
        XCTAssertTrue(posts.isEmpty, "no HTTPS POST for a socket send")
        XCTAssertFalse(model.outbox.contains { $0.isFailed }, "the ack settles the message")
        XCTAssertEqual(hops.filter { $0.hasPrefix("phone.socket") }, ["phone.socket", "phone.socket.ack"])
        XCTAssertFalse(hops.contains("phone.post"))
        model.stop()
    }

    func testATypedMessageIsNotMarkedSpoken() async {
        let socket = FakeChatSocket()
        let model = await started(socket: socket)
        model.isVoiceMode = { true }
        model.draft = "typed while voice mode runs"
        await model.send()
        XCTAssertEqual(socket.spokenFlags, [false])
        model.stop()
    }

    func testADictatedDraftIsSentAsVoiceInputEvenWhenEditedAndATypedOneIsNot() async {
        let socket = FakeChatSocket()
        let model = await started(socket: socket)
        model.insertDictation("iron pad is great")
        model.draft += " really"
        await model.send()
        model.draft = "typed"
        await model.send()
        model.insertDictation("said")
        model.draft = ""
        model.draft = "typed after the dictation was cleared"
        await model.send()
        XCTAssertEqual(socket.voiceFlags, [true, false, false])
        model.stop()
    }

    func testAVoiceModeMessageWithComposerContentIsSentSpoken() async {
        let socket = FakeChatSocket()
        let model = await started(socket: socket)
        model.isVoiceMode = { true }
        model.draft = "typed first"
        let id = UUID().uuidString.lowercased()
        model.voiceEvent(.started(id: id, carry: true))
        model.voiceEvent(.text(id: id, text: "and then said"))
        await poll { socket.sent.count == 1 }
        XCTAssertEqual(socket.spokenFlags, [true], "the Mac tells the agent to keep its reply brief and reads it to the phone")
        model.stop()
    }

    // S3
    func testWithoutTheCapabilityTheSendUsesHTTPSAsBefore() async {
        // The mock Mac's hello has no capabilities, like an older Mac. The real connection reports that it cannot send.
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let connection = EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100)))
        let model = ChatModel(client: client, events: SharedEventSource(connection), onUnauthorized: {})
        model.socket = connection
        model.start()
        await poll { model.loaded && model.snapshot != nil }
        XCTAssertFalse(connection.canSendChat)
        model.draft = "to an older Mac"
        await model.send()
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.json["text"] as? String, "to an older Mac")
        model.stop()
    }

    func testAClosedSocketGoesToHTTPSAndANilSocketToo() async {
        let model = await started(socket: FakeChatSocket(open: false))
        model.draft = "socket is down"
        await model.send()
        XCTAssertEqual(posts.count, 1)
        model.stop()
    }

    // S4
    func testASocketThatDiesAfterTheFrameLeftResendsOverHTTPSWithTheSameClientID() async {
        let socket = FakeChatSocket(answer: .closed)
        let model = await started(socket: socket)
        model.draft = "maybe taken"
        await model.send()
        XCTAssertEqual(socket.sent.count, 1)
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.json["client_id"] as? String, socket.sent.first?.clientID, "the Mac dedupes on this id")
        XCTAssertFalse(model.outbox.contains { $0.isFailed })
        model.stop()
    }

    // S4
    func testAnUnansweredSocketSendFailsWithRetryAndRetryReusesTheClientID() async {
        let socket = FakeChatSocket(answer: .never)
        let model = await started(socket: socket)
        model.sendTimeout = .milliseconds(200)
        model.draft = "no ack"
        await model.send()
        guard let failed = model.outbox.first, failed.isFailed else { return XCTFail("the message should be marked failed") }
        XCTAssertTrue(posts.isEmpty)
        socket.answer = .ack
        await model.retry(failed.id)
        XCTAssertEqual(socket.sent.map(\.clientID), [failed.id.uuidString.lowercased(), failed.id.uuidString.lowercased()], "a retry sends the same id")
        XCTAssertFalse(model.outbox.contains { $0.isFailed })
        model.stop()
    }

    func testARefusalShowsTheMacsReasonAndSendsNothingOverHTTPS() async {
        let model = await started(socket: FakeChatSocket(answer: .refused("the message is empty")))
        model.draft = "refused"
        await model.send()
        XCTAssertEqual(model.outbox.first?.state, .failed("the message is empty"))
        XCTAssertTrue(posts.isEmpty)
        model.stop()
    }

    func testAMessageWithAnAttachmentStaysOnHTTPS() async {
        let socket = FakeChatSocket()
        let model = await started(socket: socket)
        model.attachments = [PendingAttachment(fileName: "a.txt", contentType: "text/plain", data: Data([1, 2, 3]), isImage: false)]
        model.draft = "with a file"
        await model.send()
        XCTAssertTrue(socket.sent.isEmpty)
        XCTAssertEqual(posts.count, 1)
        model.stop()
    }
}
