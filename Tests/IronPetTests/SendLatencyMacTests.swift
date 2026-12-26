import XCTest
@testable import IronPet
@testable import IronPetCore

/// A value a builder writes off the main actor and a test reads on it.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func update(_ change: (inout Value) -> Void) {
        lock.lock()
        change(&stored)
        lock.unlock()
    }
}

/// S3 of the send-latency fix: the ack for a phone message does not wait for the work that starts the agent's turn.
/// The Mac's own send is held to the same rule: its message is in the chat before the memory work, which runs off the main actor.
@MainActor
final class SendLatencyMacTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var turns: [ACPTurn] = []
    private var previousBuilder: (@Sendable (URL, String) -> String?)!
    private var previousRecall: (@Sendable (String, String?) -> String?)!
    private var previousStore: EntityMemoryStore?

    override func setUp() async throws {
        TestMemory.isolate()
        previousBuilder = ChatSession.preambleBuilder
        previousRecall = ChatSession.autoRecallBuilderSync
        previousStore = EntityMemoryStore.openStore
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = FileManager.default.temporaryDirectory
        turns = []
        chat.turnRunner = { [unowned self] turn, _ in turns.append(turn) }
        h = RemoteServerHarness(chat: chat)
    }

    override func tearDown() async throws {
        ChatSession.preambleBuilder = previousBuilder
        ChatSession.autoRecallBuilderSync = previousRecall
        if let previousStore { EntityMemoryStore.shared = previousStore }
    }

    private func elapsed(_ work: () async throws -> Void) async rethrows -> Duration {
        let start = ContinuousClock.now
        try await work()
        return ContinuousClock.now - start
    }

    func testTheAckDoesNotWaitForTheMemoryNotesOfAFirstTurn() async throws {
        // Reading the memory store takes 0.6 s here. On the Mac that work ran before the ack and held it up.
        ChatSession.preambleBuilder = { _, _ in Thread.sleep(forTimeInterval: 0.6); return "NOTES" }
        let remote = RemoteChat(api: h.api, device: "phone", uploads: RemoteUploads(directory: FileManager.default.temporaryDirectory))
        let ledger = RemoteSendLedger()
        var ack: RemoteSendAck?
        let took = try await elapsed { ack = try await remote.send(clientID: UUID().uuidString, ["text": "hello there"], ledger: ledger) }
        print("send-latency recv->ack with a 600 ms memory build: \(took)")
        XCTAssertLessThan(took, .milliseconds(300))
        XCTAssertEqual(ack?.outcome, "sent")
        XCTAssertNotNil(ack?.itemID, "the ack names the user's message")
        XCTAssertTrue(chat.isRunning, "a second message queues behind the turn at once")

        for _ in 0..<200 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(turns.first?.preamble?.hasPrefix("NOTES") == true, "the turn still carries the notes")
        XCTAssertEqual(turns.count, 1)
    }

    func testAStopBeforeTheNotesAreBuiltStartsNoTurn() async throws {
        let builds = Locked<[String]>([])
        ChatSession.preambleBuilder = { _, first in builds.update { $0.append(first) }; return "NOTES" }
        let origin = ChatOrigin(client: "ios", ref: "phone", device: "phone")
        // Submit and stop with no suspension in between, so the deferred build cannot run before the stop.
        chat.submit("first message", from: origin)
        XCTAssertTrue(chat.isRunning, "the turn is marked running at once")
        XCTAssertTrue(builds.value.isEmpty, "the notes are not built before the ack returns")
        chat.stop()
        // A second message is the marker. The deferred build of the first message was queued before it, so once the second
        // message's turn has started, the first one has already run and found its turn stopped.
        chat.submit("second message", from: origin)
        for _ in 0..<500 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(builds.value, ["second message"], "the stopped message never builds notes")
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(turns.first?.prompt.contains("second message") == true, "the only turn is the second message's")
    }

    // MARK: The Mac's own send

    private func macModel() -> ChatHarness { ChatHarness(session: chat) }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// S1 and S3: a slow memory lookup does not hold the message back, and the turn still carries the recalled memories and the notes.
    func testAMessageShowsWhileTheMemoryLookupRunsAndTheTurnStillGetsIt() async throws {
        ChatSession.preambleBuilder = { _, _ in "NOTES" }
        ChatSession.autoRecallBuilderSync = { _, _ in Thread.sleep(forTimeInterval: 0.6); return "<recalled-memory>RECALLED</recalled-memory>" }
        let mac = macModel()
        mac.model.input = "what does the deploy pipeline use"
        let took = await elapsed { mac.model.send() }
        print("send-latency mac send() to the message in items with a 600 ms recall: \(took)")
        XCTAssertLessThan(took, .milliseconds(50))
        XCTAssertEqual(mac.model.items.map(\.kind), [.user("what does the deploy pipeline use")])
        XCTAssertEqual(mac.model.input, "")
        await mac.model.settle()
        try await waitFor("the turn starts") { !turns.isEmpty }
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(turns[0].preamble?.hasPrefix("NOTES") == true, "the notes are the turn's preamble")
        XCTAssertEqual(turns.item(0)?.prompt.contains("RECALLED"), true, "the recalled block is in the turn's prompt")
        XCTAssertEqual(mac.model.items.map(\.id), chat.items.map(\.id), "the window's copy is the chat's message, not a second one")
    }

    /// S2 and S3: the same for the notes of a new chat.
    func testAMessageShowsWhileTheMemoryNotesAreBuiltAndTheTurnStillGetsThem() async throws {
        ChatSession.preambleBuilder = { _, _ in Thread.sleep(forTimeInterval: 0.6); return "NOTES" }
        ChatSession.autoRecallBuilderSync = { _, _ in "<recalled-memory>RECALLED</recalled-memory>" }
        let mac = macModel()
        mac.model.input = "what does the deploy pipeline use"
        let took = await elapsed { mac.model.send() }
        print("send-latency mac send() to the message in items with a 600 ms notes build: \(took)")
        XCTAssertLessThan(took, .milliseconds(50))
        XCTAssertEqual(mac.model.items.map(\.kind), [.user("what does the deploy pipeline use")])
        XCTAssertEqual(mac.model.input, "")
        await mac.model.settle()
        try await waitFor("the turn starts") { !turns.isEmpty }
        XCTAssertTrue(turns[0].preamble?.hasPrefix("NOTES") == true)
        XCTAssertEqual(turns.item(0)?.prompt.contains("RECALLED"), true)
    }

    /// S4: a stop before the lookup is done starts no turn, and the message is in the window once.
    func testAStopBeforeTheMemoryLookupIsDoneStartsNoTurnAndKeepsTheMessageOnce() async throws {
        ChatSession.preambleBuilder = { _, _ in Thread.sleep(forTimeInterval: 0.3); return "NOTES" }
        ChatSession.autoRecallBuilderSync = { _, _ in nil }
        let mac = macModel()
        mac.model.input = "first message"
        mac.model.send()
        await mac.model.settle()
        XCTAssertTrue(chat.isRunning, "the turn is marked running while the notes build")
        await mac.model.stopNow()
        try await Task.sleep(nanoseconds: 600_000_000)
        await mac.model.settle()
        XCTAssertTrue(turns.isEmpty, "the stopped message starts no turn")
        XCTAssertEqual(mac.model.items.filter { $0.kind == .user("first message") }.count, 1)
        XCTAssertEqual(chat.items.filter { $0.kind == .user("first message") }.count, 1)
    }

    /// S0: where the time goes between Send and the agent's start, with a memory of 300 people and 5,000 claims and a thread of 2,000
    /// items. It prints the numbers and asserts nothing about them.
    func testMeasureWhereASendSpendsItsTime() async throws {
        let store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
        EntityMemoryStore.shared = store
        for claim in 0..<5_000 {
            let person = claim % 300
            _ = try store.remember("Person \(person) prefers deploy pipeline option \(claim) for service \(claim % 40)", scope: .people,
                                   person: "Person \(person)", source: "chat:seed").get()
        }
        chat.items = (0..<2_000).map { ChatItem(kind: $0 % 2 == 0 ? .user("question \($0)") : .assistant("answer \($0)")) }
        let mac = macModel()
        let text = "what does Person 17 prefer for the deploy pipeline of service 7"
        let marks = Locked<[String: Duration]>([:])
        let start = Locked<ContinuousClock.Instant>(.now)
        let mark: @Sendable (String) -> Void = { name in marks.update { $0[name] = $0[name] ?? ContinuousClock.now - start.value } }
        let realNotes = ChatSession.preambleBuilder
        let realRecall = ChatSession.autoRecallBuilderSync
        ChatSession.preambleBuilder = { workspace, first in let notes = realNotes(workspace, first); mark("preamble built"); return notes }
        ChatSession.autoRecallBuilderSync = { query, preamble in let block = realRecall(query, preamble); mark("recall done"); return block }
        chat.turnRunner = { [unowned self] turn, _ in mark("turn launched"); turns.append(turn) }
        mac.model.input = text
        let watched = Task { @MainActor in
            while !Task.isCancelled {
                if mac.model.items.contains(where: { $0.kind == .user(text) }) { mark("message in the window's items") }
                if chat.items.contains(where: { $0.kind == .user(text) }) { mark("message in the chat's items") }
                await Task.yield()
            }
        }
        start.update { $0 = .now }
        mac.model.send()
        mark("send() returned")
        if mac.model.items.contains(where: { $0.kind == .user(text) }) { mark("message in the window's items") }
        try await waitFor("the turn starts") { !turns.isEmpty }
        watched.cancel()
        await mac.model.settle()
        let order = ["send() returned", "message in the window's items", "message in the chat's items", "preamble built", "recall done", "turn launched"]
        print("send-latency mac, 300 people, 5000 claims, 2000 items: "
              + order.map { "\($0) \(marks.value[$0].map { "\($0)" } ?? "never")" }.joined(separator: ", "))
        XCTAssertNotNil(marks.value["turn launched"])
        XCTAssertTrue(turns[0].preamble?.contains("<memory") == true, "the notes came from the seeded store")
    }
}
