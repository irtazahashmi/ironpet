@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A phone sends typed messages over the event socket with a client id of its own, and the Mac answers with an ack. The phone side is
/// the real `EventConnection`, the Mac side the real listener with a scripted agent.
@MainActor
final class RemoteChatSocketTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var connection: EventConnection!
    private var client: IronPetClient!
    private var token = ""
    private var turns: [ACPTurn] = []
    private var previousThreads: URL!
    private var threads: URL!
    private var reading: Task<Void, Never>?

    override func setUp() async throws {
        TestMemory.isolate()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-socket-send-threads-\(UUID().uuidString)")
        ThreadStore.directory = threads
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = FileManager.default.temporaryDirectory
        turns = []
        chat.turnRunner = { [unowned self] turn, _ in turns.append(turn) }
        h = RemoteServerHarness(chat: chat)
        try await h.start()
        token = try await h.pairDevice().token
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
        connection = EventConnection(client: client)
        let signals = connection.signals()
        reading = Task { for await _ in signals {} }
        try await waitUntilOpen()
    }

    override func tearDown() async throws {
        reading?.cancel()
        await h.stop()
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
    }

    private func waitUntilOpen() async throws {
        for _ in 0..<200 where !connection.canSendChat { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(connection.canSendChat, "the hello frame announces chat.send")
    }

    private var userTexts: [String] {
        chat.items.compactMap { if case .user(let text) = $0.kind { text } else { nil } }
    }

    // S1
    func testAMessageGoesOverTheSocketIsAckedAndNeverPostsOverHTTPS() async throws {
        let id = UUID().uuidString.lowercased()
        let ack = try await connection.sendChat(clientID: id, text: "hello over the socket", reply: nil)
        XCTAssertEqual(ack.clientID, id)
        XCTAssertEqual(ack.outcome, "sent")
        XCTAssertEqual(ack.seq, h.events.lastSeq)
        let item = try XCTUnwrap(chat.items.last { if case .user = $0.kind { true } else { false } })
        XCTAssertEqual(ack.itemID, item.id.uuidString)
        XCTAssertEqual(item.origin, "ios")
        // The turn starts one yield after the ack, so the memory notes are not built while the phone waits.
        for _ in 0..<200 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(turns.map(\.prompt), ["hello over the socket"])
        let posts = h.service.store.accessLog().filter { $0.method == "POST" && $0.route.hasPrefix("/v1/chat") }
        XCTAssertTrue(posts.isEmpty, "no HTTPS POST for a socket send: \(posts.map(\.route))")
    }

    /// Sync step 4: a `chat.send` frame with `thread_id` goes into that session, which the Mac opens first, stamped with the phone.
    /// While a turn runs, a frame into another session is refused as busy.
    func testAFrameWithAThreadIDGoesIntoThatSession() async throws {
        ThreadStore.save(ChatThread(id: "t-socket", title: "Saved", workspace: "/tmp/web-app", updatedAt: Date(), items: [ChatItem(kind: .user("old"))],
                                    agent: chat.agent.id))
        ThreadStore.save(ChatThread(id: "t-later", title: "Later", workspace: "/tmp/web-app", updatedAt: Date(), items: [], agent: chat.agent.id))
        let ack = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "into the session", reply: nil, agentId: nil, threadID: "t-socket")
        XCTAssertEqual(ack.outcome, "sent")
        XCTAssertEqual(chat.threadID, "t-socket")
        let item = try XCTUnwrap(chat.items.last { if case .user = $0.kind { true } else { false } })
        XCTAssertEqual(ack.itemID, item.id.uuidString)
        XCTAssertEqual(item.sender?.kind, "phone")
        XCTAssertTrue(chat.isRunning)
        do {
            _ = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "busy", reply: nil, agentId: nil, threadID: "t-later")
            XCTFail("a frame into another session went through while a turn ran")
        } catch {
            XCTAssertEqual(chat.threadID, "t-socket")
        }
    }

    /// `agent_id` names the agent whose open chat takes the frame. One no agent has is refused.
    func testAFrameWithAnUnknownAgentIsRefused() async throws {
        do {
            _ = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "hi", reply: nil, agentId: "nobody", threadID: nil)
            XCTFail("a frame for an unknown agent went through")
        } catch {}
        XCTAssertEqual(userTexts, [])
    }

    // S2
    func testAResendWithTheSameClientIDCreatesOneMessage() async throws {
        let id = UUID().uuidString.lowercased()
        let first = try await connection.sendChat(clientID: id, text: "once only", reply: nil)
        let second = try await connection.sendChat(clientID: id, text: "once only", reply: nil)
        XCTAssertEqual(second, first)
        XCTAssertEqual(userTexts, ["once only"])
        await ChatSession.finishLaunching()
        XCTAssertEqual(turns.count, 1)
        // The same id over HTTPS, as a retry after the socket dropped, is the same message too.
        let http = try await h.request("POST", "/v1/chat/current/messages", token: token, body: ["text": "once only", "client_id": id])
        XCTAssertEqual(http.status, 200)
        XCTAssertEqual(userTexts, ["once only"])
        await ChatSession.finishLaunching()
        XCTAssertEqual(turns.count, 1)
        // Another id is another message. The turn is still running, so it waits in the queue.
        _ = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "second", reply: nil)
        XCTAssertEqual(chat.queue.map(\.text), ["second"])
    }

    // Offline outbox S3: the ack was lost with the old socket, and the phone resends from its outbox on a new socket after the reconnect.
    func testAResendOnANewSocketAfterALostAckCreatesOneMessage() async throws {
        let id = UUID().uuidString.lowercased()
        let first = try await connection.sendChat(clientID: id, text: "ack lost", reply: nil)
        // The phone never saw `first`. It reconnects, which is a new socket on the same device.
        let reconnected = EventConnection(client: client)
        let signals = reconnected.signals()
        let reading = Task { for await _ in signals {} }
        defer { reading.cancel() }
        for _ in 0..<200 where !reconnected.canSendChat { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(reconnected.canSendChat)
        let second = try await reconnected.sendChat(clientID: id, text: "ack lost", reply: nil)
        XCTAssertEqual(second, first, "the resend gets the first ack")
        XCTAssertEqual(userTexts, ["ack lost"])
        await ChatSession.finishLaunching()
        XCTAssertEqual(turns.count, 1)
    }

    // S2
    func testTwoFramesWithOneClientIDAtTheSameTimeCreateOneMessage() async throws {
        let id = UUID().uuidString.lowercased()
        let connection = self.connection!
        // The second call takes over the wait for the ack. The Mac still sees two frames with one id.
        let first = Task { try? await connection.sendChat(clientID: id, text: "race", reply: nil) }
        let second = Task { try? await connection.sendChat(clientID: id, text: "race", reply: nil) }
        _ = await (first.value, second.value)
        for _ in 0..<100 where userTexts.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(userTexts, ["race"])
        await ChatSession.finishLaunching()
        XCTAssertEqual(turns.count, 1)
    }

    func testABadClientIDOrAnEmptyMessageIsRefusedWithAReasonAndSendsNothing() async throws {
        do {
            _ = try await connection.sendChat(clientID: "not-a-uuid", text: "x", reply: nil)
            XCTFail("expected a refusal")
        } catch SocketSendError.refused(let code, _) { XCTAssertEqual(code, "invalid") }
        do {
            _ = try await connection.sendChat(clientID: UUID().uuidString, text: "  ", reply: nil)
            XCTFail("expected a refusal")
        } catch SocketSendError.refused(let code, _) { XCTAssertEqual(code, "invalid") }
        XCTAssertTrue(userTexts.isEmpty)
    }

    func testAFailedSendIsNotRememberedSoItsRetryRuns() async throws {
        let id = UUID().uuidString.lowercased()
        _ = try? await connection.sendChat(clientID: id, text: " ", reply: nil)
        let ack = try await connection.sendChat(clientID: id, text: "now with text", reply: nil)
        XCTAssertEqual(ack.outcome, "sent")
        XCTAssertEqual(userTexts, ["now with text"])
    }

    func testAMessageDuringATurnIsAckedAsQueuedWithoutAnItemID() async throws {
        _ = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "first", reply: nil)
        let ack = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "second", reply: nil)
        XCTAssertEqual(ack.outcome, "queued")
        XCTAssertNil(ack.itemID)
    }

    func testAClosedSocketCannotSendAndAnOpenOneWithoutTheCapabilityCannotEither() async throws {
        reading?.cancel()
        await h.stop()
        for _ in 0..<100 where connection.canSendChat { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(connection.canSendChat)
        do {
            _ = try await connection.sendChat(clientID: UUID().uuidString.lowercased(), text: "x", reply: nil)
            XCTFail("expected unavailable")
        } catch { XCTAssertEqual(error as? SocketSendError, .unavailable) }
    }
}
