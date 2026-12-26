import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// A request the desktop agent handed over is a spoken message of the chat: its words, a chip with the window, and the whole answer read
/// aloud however late it comes.
@MainActor
final class ChatHandoverSpeechTests: XCTestCase {
    private var fake: FakeSpeechOutput!
    private var session: ChatSession!
    private var deliver: [(AgentEvent) -> Void] = []
    private var steered: [String] = []
    private var prompts: [String] = []

    override func setUp() async throws {
        TestMemory.isolate()
        fake = FakeSpeechOutput()
        fake.isEnabled = { true }
        session = ChatSession(restore: false, speech: fake)
        session.workspace = FileManager.default.temporaryDirectory
        deliver = []; steered = []; prompts = []
        session.turnRunner = { [unowned self] turn, onEvent in prompts.append(turn.prompt); deliver.append(onEvent) }
        session.steerRunner = { [unowned self] turn in steered.append(turn.prompt); return .delivered }
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func waitUntil(_ what: String, _ check: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while !check(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !check() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    private var userItems: [ChatSession.Item] { session.items.filter { if case .user = $0.kind { true } else { false } } }
    private var userTexts: [String] { userItems.compactMap { if case .user(let text) = $0.kind { text } else { nil } } }
    private var chip: FrontSelection? {
        FrontSelection.handover(text: nil, appName: "Mail", windowTitle: "Inbox", note: "opened Safari")
    }

    // MARK: S1

    func testTheChatGetsOneSpokenMessageWithExactlyTheUsersWords() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        XCTAssertEqual(userTexts, ["check my email"], "one message, the words as said")
        XCTAssertEqual(userItems.first?.origin, ChatSession.voiceOrigin)
        XCTAssertEqual(userItems.first?.selection?.appName, "Mail")
        XCTAssertFalse(userItems.first?.selection?.hasText ?? true)
        let prompt = prompts.first ?? ""
        XCTAssertTrue(prompt.contains("The user was looking at Mail \u{2014} Inbox."), prompt)
        XCTAssertTrue(prompt.contains("check my email"), prompt)
        XCTAssertTrue(prompt.contains("opened Safari"), prompt)
    }

    // MARK: S2

    func testAnAnswerThatComesMinutesLaterIsReadWhole() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        // No timeout is anywhere in the path: the events can come at any time. The first words arrive after a long wait, with tools between.
        try? await Task.sleep(nanoseconds: 50_000_000)
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read mail"))
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("You have three new emails. "))
        deliver.at(0)(.toolStarted(id: "t2", summary: "Read mail"))
        deliver.at(0)(.toolFinished(id: "t2", ok: true))
        deliver.at(0)(.assistant("One is from Nora about Thursday. "))
        deliver.at(0)(.assistant("The other two are newsletters."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails.", "One is from Nora about Thursday.", "The other two are newsletters."])
    }

    func testTheAnswerIsReadWithoutTheDesktopAgentsSpeakRepliesSwitch() async {
        // The chat decides on its own switch and the active agent, never on the desktop agent's.
        session.speaksReplies = { true }
        XCTAssertEqual(session.submitLocal("what is this", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("It is a chart. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["It is a chart."])
    }

    // Part AG, S274 and S275
    private let handover = ChatHandover(reason: "needs an answer", note: "opened Safari")

    func testAHandoverReplyIsNotReadAloudWithSpeakRepliesOff() async {
        session.speakHandoverReplies = { false }
        XCTAssertEqual(session.submitLocal("what is this", files: [], reply: nil, selection: chip, spoken: true, handover: handover), .sent)
        await settle()
        XCTAssertFalse(prompts[0].contains(ReplySpeech.note), "no spoken summary is asked for")
        XCTAssertTrue(prompts[0].contains(WordListAgent.spokenMarker), "the words were still transcribed speech")
        deliver.at(0)(.assistant("It is a chart. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(fake.spoken.isEmpty)
    }

    func testAHandoverReplyIsReadAloudWithSpeakRepliesOn() async {
        session.speakHandoverReplies = { true }
        XCTAssertEqual(session.submitLocal("what is this", files: [], reply: nil, selection: chip, spoken: true, handover: handover), .sent)
        await settle()
        deliver.at(0)(.assistant("It is a chart. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["It is a chart."])
    }

    func testAMessageSpokenIntoVoiceModeIsReadAloudWithTheSettingOff() async {
        session.speakHandoverReplies = { false }
        XCTAssertEqual(session.submitLocal("what is this", files: [], reply: nil, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("It is a chart. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["It is a chart."])
    }

    func testAHandoverReplyGetsACardOnlyWhenNoChatWindowIsOnScreen() async {
        session.speakHandoverReplies = { false }
        var cards: [String] = []
        session.onHandoverReply = { cards.append($0) }
        session.isVisible = true
        XCTAssertEqual(session.submitLocal("what is this", files: [], reply: nil, selection: chip, spoken: true, handover: handover), .sent)
        await settle()
        deliver.at(0)(.assistant("It is a chart."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(cards.isEmpty, "the reply is already in front of him")
        session.isVisible = false
        XCTAssertEqual(session.submitLocal("and this", files: [], reply: nil, selection: chip, spoken: true, handover: handover), .sent)
        await waitUntil("the second turn") { deliver.count == 2 }
        deliver.at(1)(.assistant("It is a table."))
        deliver.at(1)(.finished(error: nil))
        await settle()
        XCTAssertEqual(cards, ["It is a table.\nFull reply in the chat."])
    }

    func testDuringACallTheAnswerStaysInTheChat() async {
        session.isQuiet = { true }
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("Three new emails. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(fake.spoken.isEmpty)
        XCTAssertTrue(session.items.contains { if case .assistant = $0.kind { true } else { false } })
    }

    // MARK: S3

    func testWhileTheMainAgentWorksTheRequestGoesIntoTheRunningTurn() async {
        XCTAssertEqual(session.submitLocal("first", files: [], reply: nil, spoken: true), .sent)
        await settle()
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .queued)
        await waitUntil("the steered message") { userTexts.count == 2 }
        XCTAssertEqual(userTexts.last, "check my email")
        XCTAssertTrue(steered.last?.contains("The user was looking at Mail") ?? false, steered.last ?? "")
        XCTAssertEqual(prompts.count, 1, "no second turn")
    }

    func testWithoutSteeringTheRequestWaitsInTheQueueAndRunsNext() async {
        session.steerRunner = nil
        XCTAssertEqual(session.submitLocal("first", files: [], reply: nil, spoken: true), .sent)
        await settle()
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .queued)
        await settle()
        XCTAssertEqual(userTexts, ["first"], "it waits")
        XCTAssertEqual(session.queue.count, 1)
        deliver.at(0)(.assistant("Done. "))
        deliver.at(0)(.finished(error: nil))
        await waitUntil("the queued request") { prompts.count == 2 }
        XCTAssertEqual(userTexts.last, "check my email")
    }

    // MARK: S10

    func testTalkingOverALineStopsThatMessageAndTheNextOneAfterAToolCallIsRead() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("You have three new emails. "))
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails."])
        let stops = fake.stops
        session.cutReply()
        XCTAssertEqual(fake.stops, stops + 1)
        deliver.at(0)(.assistant("One is from Nora. "))
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read mail"))
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("Nora asks about Thursday. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails.", "Nora asks about Thursday."],
                       "the rest of the cut message is skipped, what follows the tool call is read")
    }

    func testTheStopButtonStillEndsTheReadingForTheWholeTurn() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("You have three new emails. "))
        fake.stop()
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read mail"))
        deliver.at(0)(.assistant("Nora asks about Thursday. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails."])
    }

    func testCuttingWhileNothingIsReadDoesNotSilenceTheTurn() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        let stops = fake.stops
        session.cutReply()
        XCTAssertEqual(fake.stops, stops, "nothing was playing, so nothing was stopped")
        deliver.at(0)(.assistant("Three new emails. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Three new emails."])
    }

    func testAnEscDuringACutMessageStillEndsTheTurnsReading() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("You have three new emails. "))
        session.cutReply()
        session.stop()
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read mail"))
        deliver.at(0)(.assistant("Nora asks about Thursday. "))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails."])
    }

    func testCuttingAfterTheMessageEndedAtItsToolCallStillReadsTheNextMessage() async {
        XCTAssertEqual(session.submitLocal("check my email", files: [], reply: nil, selection: chip, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("You have three new emails. "))
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read mail"))
        // The first line is still playing when the user talks over it: that message was already over, so the next one is not cut.
        session.cutReply()
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("Nora asks about Thursday. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["You have three new emails.", "Nora asks about Thursday."])
    }
}
