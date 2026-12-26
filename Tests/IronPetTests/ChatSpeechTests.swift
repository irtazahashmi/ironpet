import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class ChatSpeechTests: XCTestCase {
    private var session: ChatSession!
    private var h: ChatHarness!
    private var deliver: [(AgentEvent) -> Void] = []
    /// The turns the agent received, in order.
    private var turns: [ACPTurn] = []
    /// What was sent to the speech server, in order.
    private var spoken: [String] = []

    override func setUp() async throws {
        TestMemory.isolate()
        h = ChatHarness(); session = h.session
        session.workspace = FileManager.default.temporaryDirectory
        deliver = []
        turns = []
        spoken = []
        session.turnRunner = { [unowned self] turn, onEvent in
            turns.append(turn)
            deliver.append(onEvent)
        }
        session.speech.isEnabled = { true }
        // Recorded, then cut short, so no audio device is needed.
        session.player.synthesize = { [unowned self] text in
            spoken.append(text)
            throw CancellationError()
        }
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func say(_ text: String) async {
        await h.model.sendSpokenNow(text)
        await settle()
    }

    private func type(_ text: String) async {
        h.model.input = text
        await h.model.sendNow()
        await settle()
    }

    private func answer(_ index: Int, _ text: String, error: String? = nil) async {
        await settle()
        deliver.at(index)(.assistant(text))
        deliver.at(index)(.finished(error: error))
        await settle()
    }

    private func lastReply() throws -> ChatSession.Item {
        try XCTUnwrap(session.items.last { if case .assistant = $0.kind { true } else { false } })
    }

    // MARK: A spoken message is a normal user message in the chat

    func testSpokenMessageIsAUserMessageMarkedAsVoice() async throws {
        await type("first typed")
        await answer(0, "Typed answer.")
        await say("what changed?")
        let user = try XCTUnwrap(session.items.last { if case .user("what changed?") = $0.kind { true } else { false } })
        XCTAssertEqual(user.origin, ChatSession.voiceOrigin)
        XCTAssertNil(session.items.first { if case .user("first typed") = $0.kind { true } else { false } }?.origin)
        XCTAssertFalse(session.items.contains { $0.origin == ChatSession.voiceOrigin && $0.id != user.id })
    }

    // MARK: The whole reply is spoken

    func testReplyToASpokenMessageIsSpokenSentenceBySentence() async throws {
        await say("what changed?")
        await answer(0, "Two files changed.\n\nThe details are in [the diff](https://example.com/d):\n\n- `a.swift`\n- **b.swift**")
        XCTAssertEqual(spoken, ["Two files changed.", "The details are in the diff:", "b.swift."],
                       "markdown is read as plain words, with no symbols or URLs")
        let reply = try lastReply()
        guard case .assistant(let text) = reply.kind else { return XCTFail("no reply") }
        XCTAssertTrue(text.contains("[the diff](https://example.com/d)"), "the chat keeps the markdown")
    }

    func testEachSentenceIsSpokenAsSoonAsItIsComplete() async {
        await say("what changed?")
        await settle()
        deliver.at(0)(.assistant("Two files"))
        await settle()
        XCTAssertEqual(spoken, [], "the sentence is not complete yet")
        deliver.at(0)(.assistant(" changed. Both are"))
        await settle()
        XCTAssertEqual(spoken, ["Two files changed."], "spoken while the rest of the reply is still being written")
        deliver.at(0)(.assistant(" tests. And done."))
        await settle()
        XCTAssertEqual(spoken, ["Two files changed.", "Both are tests."], "the last full stop waits for what follows it")
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(spoken, ["Two files changed.", "Both are tests.", "And done."], "nothing is read twice")
    }

    func testAMessageBeforeAToolIsSpokenWhileTheToolRuns() async {
        await say("fix the build")
        await settle()
        deliver.at(0)(.assistant("Looking into it"))
        await settle()
        XCTAssertEqual(spoken, [], "no punctuation yet")
        let written = Date()
        deliver.at(0)(.toolStarted(id: "t1", summary: "Run tests"))
        await settle()
        XCTAssertEqual(spoken, ["Looking into it"], "the message is complete once the tool starts, and the tool is still running")
        XCTAssertLessThan(Date().timeIntervalSince(written), 1.5, "heard within 1.5 seconds, before the tool finishes")
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("All fixed."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(spoken, ["Looking into it", "All fixed."])
    }

    func testTwoToolCallsAreNarratedBeforeAndAfterEachOne() async {
        await say("fix the build")
        await settle()
        deliver.at(0)(.assistant("Okay, I need to check a few things."))
        deliver.at(0)(.toolStarted(id: "t1", summary: "Read Package.swift"))
        await settle()
        XCTAssertEqual(spoken, ["Okay, I need to check a few things."], "the acknowledgement is heard before the first tool finishes")
        deliver.at(0)(.toolFinished(id: "t1", ok: true))
        deliver.at(0)(.assistant("The manifest is missing a target. I will add it."))
        deliver.at(0)(.toolStarted(id: "t2", summary: "Edit Package.swift"))
        await settle()
        XCTAssertEqual(spoken.count, 3, "the line about the first result is heard while the second tool runs")
        deliver.at(0)(.toolFinished(id: "t2", ok: true))
        deliver.at(0)(.assistant("The target is added. The build passes."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(spoken, ["Okay, I need to check a few things.", "The manifest is missing a target.", "I will add it.",
                                "The target is added.", "The build passes."], "in the order the agent wrote them, the answer last")
    }

    func testAReplyThatArrivesWholeAtTheEndIsStillSpoken() async {
        await say("status?")
        await answer(0, "Three things happened. First one. Then two.")
        XCTAssertEqual(spoken, ["Three things happened.", "First one.", "Then two."])
    }

    func testFencedCodeIsNotSpoken() async {
        await say("show me")
        await answer(0, "Here it is.\n```swift\nlet x = 1\n```\nThat is all.")
        XCTAssertEqual(spoken, ["Here it is.", "That is all."])
    }

    func testTheAgentIsToldToBeVeryBrief() async {
        await say("status?")
        XCTAssertEqual(turns.item(0)?.prompt.hasSuffix(ReplySpeech.note), true)
        XCTAssertEqual(turns.item(0)?.prompt.hasPrefix("status?"), true)
        XCTAssertTrue(ReplySpeech.note.contains("read out loud"))
        XCTAssertTrue(ReplySpeech.note.contains("very brief"))
        XCTAssertTrue(ReplySpeech.note.contains("natural conversation"))
        XCTAssertTrue(ReplySpeech.note.contains("Acknowledge the request"))
        XCTAssertTrue(ReplySpeech.note.contains("After each command or lookup"))
        XCTAssertTrue(ReplySpeech.note.contains("When a message arrives while you work"))
        XCTAssertFalse(ReplySpeech.note.lowercased().contains("summary"))
        XCTAssertNil(ReplySpeech.note.range(of: #"\b(one|two|three|\d+) (sentence|line)"#, options: .regularExpression), "no sentence count")
        let stored = session.items.compactMap { item -> String? in if case .user(let text) = item.kind { text } else { nil } }
        XCTAssertEqual(stored, ["status?"], "the stored message does not carry the note")
    }

    func testSpeakingOverTheReplyDropsTheRestOfTheTurn() async {
        await say("what changed?")
        await settle()
        deliver.at(0)(.assistant("First sentence. "))
        await settle()
        XCTAssertEqual(spoken, ["First sentence."])
        session.speech.stop()
        deliver.at(0)(.assistant("Second sentence. Third one."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(spoken, ["First sentence."], "nothing of the turn is read after the stop")
    }

    // MARK: Voice mode speaks, typing does not

    func testTypedMessageAfterASpokenOneIsNotSpoken() async {
        await say("what changed?")
        await answer(0, "Two files changed.")
        XCTAssertEqual(spoken, ["Two files changed."])
        await type("and the tests?")
        XCTAssertEqual(turns.item(1)?.prompt.contains(ReplySpeech.note), false, "no brief reply is asked for when nothing is read")
        await answer(1, "They pass.")
        XCTAssertEqual(spoken, ["Two files changed."], "speech output received nothing for the typed turn")
    }

    func testATypedMessageAloneIsNeverSpoken() async {
        await type("what changed?")
        XCTAssertEqual(turns.item(0)?.prompt.contains(ReplySpeech.note), false)
        await answer(0, "Two files changed.\n\nDetails.")
        XCTAssertEqual(spoken, [])
    }

    func testADictatedMessageIsNotSpoken() async {
        h.model.sendAfterDictation = true
        h.model.receiveTranscript("what changed?")
        await settle()
        XCTAssertEqual(turns.item(0)?.prompt.contains(ReplySpeech.note), false)
        await answer(0, "Two files changed.")
        XCTAssertEqual(spoken, [])
    }

    func testWithoutASpeechModelAVoiceModeReplyStaysSilentButStillShows() async throws {
        session.speech.isEnabled = { false }
        await say("what changed?")
        XCTAssertEqual(turns.item(0)?.prompt.contains(ReplySpeech.note), false)
        await answer(0, "Two files changed.\n\nDetails.")
        XCTAssertEqual(spoken, [])
        XCTAssertTrue(session.items.contains { if case .user("what changed?") = $0.kind { true } else { false } })
        guard case .assistant(let text) = try lastReply().kind else { return XCTFail("no reply") }
        XCTAssertEqual(text, "Two files changed.\n\nDetails.")
    }

    // MARK: One conversation

    func testSpokenTypedSpokenShareOneSessionAndThread() async throws {
        await say("one")
        await settle()
        deliver.at(0)(.session("agent-session"))
        await answer(0, "First.")
        let thread = try XCTUnwrap(session.threadID)
        await type("two")
        await answer(1, "Second.")
        await say("three")
        await answer(2, "Third.")
        XCTAssertEqual(turns.map(\.resume), [nil, "agent-session", "agent-session"], "every turn resumes the same agent session")
        XCTAssertEqual(session.threadID, thread)
        let users = session.items.compactMap { item -> (String, String?)? in if case .user(let text) = item.kind { (text, item.origin) } else { nil } }
        XCTAssertEqual(users.map(\.0), ["one", "two", "three"], "all three are in one transcript")
        XCTAssertEqual(users.map(\.1), [ChatSession.voiceOrigin, nil, ChatSession.voiceOrigin])
        XCTAssertEqual(spoken, ["First.", "Third."])
    }

    // MARK: What stays as it was

    func testTelegramAndAutomationRepliesAreNotRead() async {
        session.submit("status?", from: .telegram(chat: 42))
        await answer(0, "All green.")
        XCTAssertTrue(session.submitFromAutomation("check CI", automation: "ci"))
        await answer(1, "CI passed.")
        XCTAssertEqual(spoken, [])
        XCTAssertEqual(turns.item(0)?.prompt.contains(ReplySpeech.note), false)
    }

    func testQuietDuringACall() async {
        session.isQuiet = { true }
        await say("status?")
        await answer(0, "All green.")
        XCTAssertEqual(spoken, [])
    }

    func testOffNeverAsksWhetherItIsQuiet() async {
        var quietChecks = 0
        session.isQuiet = { quietChecks += 1; return false }
        session.speech.isEnabled = { false }
        await say("status?")
        await answer(0, "All green.")
        XCTAssertEqual(spoken, [])
        XCTAssertEqual(quietChecks, 0, "the quiet check polls the microphone list, so it must not run while off")
    }

    // MARK: Turn end for voice mode

    func testSpokenTurnEndFiresOnceWhenTheReplyIsDone() async {
        var ends: [Bool] = []
        session.onSpokenTurnEnded = { ends.append($0) }
        await say("status?")
        XCTAssertEqual(ends, [])
        await answer(0, "All green.")
        XCTAssertEqual(ends, [false])
    }

    func testSpokenTurnEndWaitsForQueuedMessages() async {
        var ends: [Bool] = []
        session.onSpokenTurnEnded = { ends.append($0) }
        await type("first")
        await say("then this")
        await answer(0, "First answer.")
        XCTAssertEqual(ends, [], "a queued message is still to run")
        await answer(1, "Second answer.")
        XCTAssertEqual(ends, [false])
    }

    func testSpokenTurnEndReportsAFailure() async {
        var ends: [Bool] = []
        session.onSpokenTurnEnded = { ends.append($0) }
        await say("status?")
        await answer(0, "Partial", error: "agent crashed")
        XCTAssertEqual(ends, [true])
        XCTAssertTrue(session.items.contains { if case .error("agent crashed") = $0.kind { true } else { false } }, "the failure bubble shows as before")
    }

    func testFailedTurnIsNotRead() async {
        await say("status?")
        await answer(0, "Partial", error: "agent crashed")
        XCTAssertEqual(spoken, [])
    }

    func testQueuedSpokenMessageKeepsItsMarkAndIsReadWhenItsTurnEnds() async {
        await type("first")
        await say("then this")
        XCTAssertEqual(session.queue.count, 1)
        await answer(0, "First answer.")
        XCTAssertEqual(spoken, [], "the typed turn is not read")
        await answer(1, "Second answer.")
        XCTAssertEqual(spoken, ["Second answer."])
    }

    // MARK: Speech while a turn runs is queued like typed text

    private func queuedTexts() -> [String] { session.queue.map(\.text) }

    func testASpokenMessageDuringARunningTurnIsQueuedAndDoesNotCancelIt() async {
        await type("first")
        await say("and this")
        XCTAssertEqual(queuedTexts(), ["and this"])
        XCTAssertTrue(session.isRunning, "the running turn goes on")
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(session.queue.first?.spoken == true)
    }

    func testASpokenMessageAfterBargeInStopsPlaybackIsQueuedWhileTheTurnRuns() async {
        await type("first")
        session.speech.stop()
        await say("stop, I meant tomorrow")
        XCTAssertEqual(queuedTexts(), ["stop, I meant tomorrow"], "queued, not lost")
        XCTAssertTrue(session.isRunning, "stopping the reading does not cancel the turn")
        XCTAssertFalse(session.speech.isSpeaking)
    }

    func testASpokenMessageTakesTheSameQueueAsATypedOne() async {
        await type("first")
        await type("typed")
        await say("spoken")
        XCTAssertEqual(queuedTexts(), ["typed", "spoken"], "one queue, in the order sent")
        await answer(0, "One.")
        await answer(1, "Two.")
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns.item(2)?.prompt.contains("spoken"), true)
    }

    func testTwoSpokenMessagesInOneTurnAreDeliveredInTheOrderSpoken() async {
        await type("first")
        await say("one")
        await say("two")
        XCTAssertEqual(queuedTexts(), ["one", "two"])
        await answer(0, "A.")
        XCTAssertEqual(turns.item(1)?.prompt.contains("one"), true)
        await answer(1, "B.")
        XCTAssertEqual(turns.item(2)?.prompt.contains("two"), true)
    }

    func testSpeechThatInterruptsReadingAloudStopsItAndIsStillQueued() async {
        session.player.synthesize = { _ in try await Task.sleep(nanoseconds: 10_000_000_000); return Data() }
        await say("status?")
        deliver.at(0)(.assistant("Summary line.\n\nMore."))
        await settle()
        XCTAssertTrue(session.speech.isSpeaking)
        await say("one more thing")
        XCTAssertFalse(session.speech.isSpeaking, "reading stops")
        XCTAssertEqual(queuedTexts(), ["one more thing"])
    }

    func testASpokenMessageWithNoRunningTurnIsSentAtOnce() async {
        await say("hello")
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(session.queue.isEmpty)
    }

    func testSpeakerButtonReadsAnyReplyInFull() async throws {
        await type("status?")
        await answer(0, "All green.\n\nEverything passed.")
        XCTAssertEqual(spoken, [])
        session.toggleSpeech(try lastReply())
        await settle()
        XCTAssertEqual(spoken, ["All green."], "the first chunk of the whole reply")
    }

    func testButtonShowsWithAModel() {
        var speech = Config.Speech()
        XCTAssertTrue(speech.canSpeak, "the default Kokoro model counts")
        speech.model = "  "
        XCTAssertFalse(speech.canSpeak)
    }

    func testFailedRequestShowsTheSpeechError() async {
        struct Down: LocalizedError { var errorDescription: String? { "voice server unreachable" } }
        session.speech.isEnabled = { false }
        session.player.synthesize = { _ in throw Down() }
        session.toggleSpeech(.init(kind: .assistant("Hello there.")))
        await settle()
        XCTAssertTrue(session.items.contains { if case .error("voice server unreachable") = $0.kind { true } else { false } })
        XCTAssertNil(session.speech.speakingID)
    }

    func testSendingStopsSpeech() async {
        session.player.synthesize = { _ in try await Task.sleep(nanoseconds: 10_000_000_000); return Data() }
        let item = ChatSession.Item(kind: .assistant("Long reply."))
        session.toggleSpeech(item)
        XCTAssertEqual(session.speech.speakingID, item.id)
        await type("interrupting")
        XCTAssertNil(session.speech.speakingID)
    }

    // MARK: The finished bubble

    func testASpokenReplySkipsTheFinishedBubble() async {
        var bubbles: [String] = []
        session.isVisible = false
        session.onAttention = { bubbles.append($0) }
        await say("what changed?")
        await answer(0, "Two files changed.")
        XCTAssertEqual(spoken, ["Two files changed."])
        XCTAssertEqual(bubbles, [])
    }

    func testAFailedSpokenTurnStillShowsTheFailureBubble() async {
        var bubbles: [String] = []
        session.isVisible = false
        session.onAttention = { bubbles.append($0) }
        await say("what changed?")
        await answer(0, "Two files changed.", error: "boom")
        XCTAssertEqual(bubbles.count, 1)
        XCTAssertTrue(bubbles[0].contains("failed"))
    }

    func testATypedTurnWithTheSpeakerOffStillShowsTheFinishedBubble() async {
        var bubbles: [String] = []
        session.isVisible = false
        session.speech.isEnabled = { false }
        session.onAttention = { bubbles.append($0) }
        await type("typed while hidden")
        await answer(0, "Done.")
        XCTAssertEqual(bubbles.count, 1)
        XCTAssertTrue(bubbles[0].contains("finished your task"))
    }
}
