import XCTest
@testable import IronPet
@testable import IronPetCore

/// S3 of the send-latency fix: the ack for a phone message does not wait for the work that starts the agent's turn.
@MainActor
final class SendLatencyMacTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var turns: [ACPTurn] = []
    private var previousBuilder: ((URL, String) -> String?)!

    override func setUp() async throws {
        TestMemory.isolate()
        previousBuilder = ChatSession.preambleBuilder
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = FileManager.default.temporaryDirectory
        turns = []
        chat.turnRunner = { [unowned self] turn, _ in turns.append(turn) }
        h = RemoteServerHarness(chat: chat)
    }

    override func tearDown() async throws { ChatSession.preambleBuilder = previousBuilder }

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
        var builds: [String] = []
        ChatSession.preambleBuilder = { _, first in builds.append(first); return "NOTES" }
        let origin = ChatOrigin(client: "ios", ref: "phone", device: "phone")
        // Submit and stop with no suspension in between, so the deferred build cannot run before the stop.
        chat.submit("first message", from: origin)
        XCTAssertTrue(chat.isRunning, "the turn is marked running at once")
        XCTAssertTrue(builds.isEmpty, "the notes are not built before the ack returns")
        chat.stop()
        // A second message is the marker. The deferred build of the first message was queued before it, so once the second
        // message's turn has started, the first one has already run and found its turn stopped.
        chat.submit("second message", from: origin)
        for _ in 0..<500 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(builds, ["second message"], "the stopped message never builds notes")
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(turns.first?.prompt.contains("second message") == true, "the only turn is the second message's")
    }
}
