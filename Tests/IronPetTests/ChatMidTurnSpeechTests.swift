import XCTest
@testable import IronPet
@testable import IronPetCore

/// A message sent while a spoken turn runs keeps the rest of the reply spoken and in the chat. Only an explicit stop silences it.
@MainActor
final class ChatMidTurnSpeechTests: XCTestCase {
    private var fake: FakeSpeechOutput!
    private var session: ChatSession!
    private var deliver: [(AgentEvent) -> Void] = []
    private var steered: [String] = []

    override func setUp() async throws {
        TestMemory.isolate()
        fake = FakeSpeechOutput()
        fake.isEnabled = { true }
        session = ChatSession(restore: false, speech: fake)
        // A new session reads its chat and voice model from UserDefaults.standard, which every test process on the machine shares through
        // com.apple.dt.xctest.tool.plist. A voice model left there by another test or run makes a typed message wait for the turn's end
        // instead of steering it. Both models are set here so the test does not depend on that state.
        session.model = nil
        session.voiceModel = nil
        session.workspace = FileManager.default.temporaryDirectory
        deliver = []; steered = []
        session.turnRunner = { [unowned self] _, onEvent in deliver.append(onEvent) }
        session.steerRunner = { [unowned self] turn in steered.append(turn.prompt); return .delivered }
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func waitUntil(_ what: String, _ check: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while !check(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !check() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    private var userTexts: [String] {
        session.items.compactMap { if case .user(let text) = $0.kind { text } else { nil } }
    }

    private var assistantTexts: [String] {
        session.items.compactMap { if case .assistant(let text) = $0.kind { text } else { nil } }
    }

    private func startSpokenTurn() async {
        XCTAssertEqual(session.submitLocal("first", files: [], reply: nil, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("Looking at it. "))
    }

    func testSpokenMessageMidTurnKeepsTheRestOfTheReplySpoken() async {
        await startSpokenTurn()
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil, spoken: true), .queued)
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("Tests pass. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Looking at it.", "Tests pass."])
    }

    func testSpeechStoppedByBargeInBeforeTheMessageDoesNotSilenceTheReply() async {
        await startSpokenTurn()
        fake.stop()
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil, spoken: true), .queued)
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("Tests pass. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text).last, "Tests pass.")
    }

    func testBargeInThatStopsSpeechAfterTheMessageWasSubmittedDoesNotSilenceTheReply() async {
        await startSpokenTurn()
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil, spoken: true), .queued)
        fake.stop()
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("Tests pass. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text).last, "Tests pass.")
    }

    func testTypedMessageDuringASpokenTurnKeepsSpeaking() async {
        await startSpokenTurn()
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil), .queued)
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("Tests pass. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Looking at it.", "Tests pass."])
    }

    func testMessageFromAnotherClientDoesNotUndoAStop() async {
        await startSpokenTurn()
        fake.stop()
        session.submit("from the phone", from: ChatOrigin(client: "test", ref: "1"))
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("More text. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Looking at it."])
    }

    func testStopKeepsTheRestOfTheTurnSilent() async {
        await startSpokenTurn()
        fake.stop()
        deliver.at(0)(.assistant("More text. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Looking at it."])
    }

    func testEveryTextBlockAroundAMidTurnMessageShowsInOrder() async {
        await startSpokenTurn()
        deliver.at(0)(.toolStarted(id: "t1", summary: "Ran ls"))
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("Found two files."))
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil, spoken: true), .queued)
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("Now the tests."))
        deliver.at(0)(.toolStarted(id: "t2", summary: "Ran swift test"))
        deliver.at(0)(.assistant("They pass."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(assistantTexts.joined(separator: "|"), "Looking at it. |Found two files.|Now the tests.|They pass.")
        let kinds = session.items.map { item -> String in
            switch item.kind { case .user: "user"; case .assistant: "assistant"; case .tool: "tool"; default: "other" }
        }
        XCTAssertEqual(kinds, ["user", "assistant", "tool", "assistant", "user", "assistant", "tool", "assistant"])
    }
}
