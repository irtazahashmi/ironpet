import XCTest
@testable import IronPet
@testable import IronPetCore

/// A running turn that can take messages: queued rows become sent messages in order, and an approval holds them.
@MainActor
final class ChatSteeringTests: XCTestCase {
    private var session: ChatSession!
    private var h: ChatHarness!
    private var turns: [ACPTurn] = []
    private var deliver: [(AgentEvent) -> Void] = []
    /// What the agent received through steering, in order.
    private var steered: [String] = []
    private var steeredModels: [String?] = []
    private var outcome: ACPBackend.SteerOutcome = .delivered

    override func setUp() async throws {
        TestMemory.isolate()
        h = ChatHarness(); session = h.session
        turns = []; deliver = []; steered = []; steeredModels = []; outcome = .delivered
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { [unowned self] turn, onEvent in turns.append(turn); deliver.append(onEvent) }
        session.steerRunner = { [unowned self] turn in steered.append(turn.prompt); steeredModels.append(turn.model); return outcome }
    }

    private func settle() async { for _ in 0..<8 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    /// Waits for a condition instead of a fixed number of yields. Each steered message hops through a task and the
    /// steer runner, and under CPU load those hops need more turns than `settle` gives them.
    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ check: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !check(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !check() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    private func type(_ text: String) async {
        h.model.input = text
        await h.model.sendNow()
        await settle()
    }

    private var userTexts: [String] {
        session.items.compactMap { if case .user(let text) = $0.kind { text } else { nil } }
    }

    func testMessageTypedDuringATurnGoesIntoItAndBecomesASentMessage() async {
        await type("first")
        await type("also check the tests")
        XCTAssertEqual(steered, ["also check the tests"])
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(userTexts, ["first", "also check the tests"])
        XCTAssertEqual(turns.count, 1, "no second turn starts")
    }

    func testSpokenMessageOnAnotherModelGoesIntoTheRunningTurnOnItsModel() async {
        session.model = "main-model"
        session.voiceModel = "voice-model"
        await type("first")
        XCTAssertEqual(turns.last?.model, "main-model")
        _ = session.submitLocal("also the tests", files: [], reply: nil, spoken: true)
        await waitUntil("the spoken message steered") { steered.count == 1 }
        XCTAssertEqual(steeredModels, ["main-model"], "a running turn cannot switch to the voice model")
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(userTexts, ["first", "also the tests"])
        XCTAssertEqual(turns.count, 1)
    }

    func testSpokenMessageWaitsForTheTurnEndOnAnAgentThatDoesNotSteer() async {
        session.model = "main-model"
        session.voiceModel = "voice-model"
        session.steerRunner = nil
        await type("first")
        _ = session.submitLocal("also the tests", files: [], reply: nil, spoken: true)
        await settle()
        XCTAssertEqual(session.queue.map(\.text), ["also the tests"])
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns.last?.model, "voice-model", "the next turn starts on the voice model")
    }

    func testVoiceModeIsToldTheTurnEndedOnlyOnceTheQueuedSpokenMessageHasRun() async {
        var ended: [Bool] = []
        session.onSpokenTurnEnded = { ended.append($0) }
        session.steerRunner = nil
        await type("first")
        _ = session.submitLocal("second", files: [], reply: nil, spoken: true)
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(ended, [], "the queued message started a turn, so voice mode keeps listening")
        deliver.at(1)(.finished(error: nil))
        await settle()
        XCTAssertEqual(ended, [false])
    }

    func testSpokenMessageStaysQueuedWhenTheSteerIsRefused() async {
        session.voiceModel = "voice-model"
        outcome = .failed("nope")
        await type("first")
        _ = session.submitLocal("also the tests", files: [], reply: nil, spoken: true)
        await waitUntil("the steer was tried") { steered.count == 1 }
        await settle()
        XCTAssertEqual(session.queue.map(\.text), ["also the tests"])
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(turns.count, 2)
    }

    func testFiveMessagesWithTheThirdRemovedBeforeDeliveryArriveInOrder() async {
        session.steerRunner = { [unowned self] turn in
            steered.append(turn.prompt)
            await Task.yield()
            return .delivered
        }
        await type("start")
        // An open approval keeps all five queued, so one can be removed before delivery.
        session.handlePermission(ACPToolCall(id: "1", title: "Run", kind: "execute", rawInput: ["command": "rm -rf build"])) { _ in }
        for n in 1...5 { await type("m\(n)") }
        XCTAssertEqual(session.queue.count, 5)
        session.removeQueued(session.queue[2].id)
        session.decide(session.approvals[0], allow: true)
        await waitUntil("all four messages delivered") { userTexts.count == 5 }
        XCTAssertEqual(steered, ["m1", "m2", "m4", "m5"])
        XCTAssertEqual(userTexts, ["start", "m1", "m2", "m4", "m5"])
        XCTAssertTrue(session.queue.isEmpty)
    }

    func testAgentWithoutSteeringKeepsMessagesQueuedUntilTheTurnEnds() async {
        session.steerRunner = nil
        await type("first")
        await type("second")
        XCTAssertEqual(session.queue.map(\.text), ["second"])
        XCTAssertTrue(steered.isEmpty)
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(userTexts, ["first", "second"])
    }

    func testOpenApprovalHoldsTheMessageAndSaysSoUntilItIsAnswered() async {
        await type("first")
        session.handlePermission(ACPToolCall(id: "1", title: "Run", kind: "execute", rawInput: ["command": "rm -rf build"])) { _ in }
        XCTAssertEqual(session.approvals.count, 1)
        await type("while you wait")
        XCTAssertEqual(session.queue.map(\.text), ["while you wait"])
        XCTAssertTrue(session.queueWaitsForAnswer)
        XCTAssertTrue(steered.isEmpty)
        session.decide(session.approvals[0], allow: true)
        await settle()
        XCTAssertEqual(steered, ["while you wait"])
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertFalse(session.queueWaitsForAnswer)
    }

    func testStopReturnsUndeliveredMessagesToTheDraft() async {
        await type("first")
        session.handlePermission(ACPToolCall(id: "1", title: "Run", kind: "execute", rawInput: ["command": "rm -rf build"])) { _ in }
        await type("one")
        await type("two")
        session.stop()
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(session.takeRestoredDraft()?.text, "one\n\ntwo")
        XCTAssertTrue(steered.isEmpty)
    }

    func testAStopDuringTheMemoryLookupOfASteeredMessageSteersNothingAndKeepsTheDraft() async {
        let saved = ChatSession.autoRecallBuilderSync
        defer { ChatSession.autoRecallBuilderSync = saved }
        await type("first")
        ChatSession.autoRecallBuilderSync = { _, _ in Thread.sleep(forTimeInterval: 0.4); return nil }
        h.model.input = "while you work"
        await h.model.sendNow()
        session.stop()
        try? await Task.sleep(nanoseconds: 900_000_000)
        await settle()
        XCTAssertTrue(steered.isEmpty, "a stop before the lookup ended sends nothing to the agent")
        XCTAssertEqual(userTexts, ["first"])
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(h.model.input, "while you work", "the message is back in the draft, not lost")
    }

    func testMessageFromAnotherClientTakesTheSamePathAndHearsTheTurnEnd() async {
        var events: [ChatSession.TurnEvent] = []
        session.onTurn = { _, event in events.append(event) }
        await type("first")
        let phone = ChatOrigin(client: "ios", ref: "phone-1")
        session.submit("from the phone", from: phone)
        await settle()
        XCTAssertEqual(steered, ["from the phone"])
        XCTAssertTrue(session.queue.isEmpty)
        deliver.at(0)(.assistant("done"))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(events.contains(.finished("done")), "the phone is told how the turn it joined ended")
    }

    func testRefusedSteerLeavesTheMessageQueuedForTheTurnEnd() async {
        outcome = .failed("nope")
        await type("first")
        await type("second")
        XCTAssertEqual(session.queue.map(\.text), ["second"])
        XCTAssertEqual(steered.count, 1, "no retry loop")
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(userTexts, ["first", "second"])
    }

    func testAutomationAndNoticesWaitForTheTurnEnd() async {
        await type("first")
        session.submitFromAutomation("check things", automation: "watcher")
        await settle()
        XCTAssertEqual(session.queue.count, 1)
        XCTAssertTrue(steered.isEmpty)
    }

    private var assistantTexts: [String] {
        session.items.compactMap { if case .assistant(let text) = $0.kind { text } else { nil } }
    }

    func testReplyStreamingWhenAMessageIsSentStaysInOneBubbleAboveIt() async {
        await type("first")
        deliver.at(0)(.assistant("Its workt"))
        await type("okay let's build the debt")
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("ree is ready."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(assistantTexts, ["Its worktree is ready."])
        let kinds = session.items.map { item -> String in
            switch item.kind { case .user: "user"; case .assistant: "assistant"; default: "other" }
        }
        XCTAssertEqual(kinds, ["user", "assistant", "user"])
    }

    func testSenderIsToldTheWholeReplyWhenItGrewAboveASteeredMessage() async {
        var events: [ChatSession.TurnEvent] = []
        session.onTurn = { _, event in events.append(event) }
        await type("first")
        let phone = ChatOrigin(client: "ios", ref: "phone-1")
        deliver.at(0)(.assistant("Its workt"))
        session.submit("from the phone", from: phone)
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.assistant("ree is ready."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(events.contains(.finished("Its worktree is ready.")))
    }

    func testAToolStepAfterTheMessageStartsANewReplyBelowIt() async {
        await type("first")
        deliver.at(0)(.assistant("Looking."))
        await type("also check the tests")
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.toolStarted(id: "t1", summary: "Ran swift test"))
        deliver.at(0)(.assistant("Passed."))
        XCTAssertEqual(assistantTexts, ["Looking.", "Passed."])
        XCTAssertEqual(session.items.last.map { if case .assistant = $0.kind { true } else { false } }, true)
    }

    func testTheNextTurnAfterAFinishedReplyOpensANewReplyBelowTheMessage() async {
        await type("first")
        deliver.at(0)(.assistant("Its workt"))
        await type("second")
        await waitUntil("the steered message") { userTexts.count == 2 }
        deliver.at(0)(.finished(error: nil))
        await settle()
        await type("third")
        deliver.at(1)(.assistant("Answer."))
        XCTAssertEqual(assistantTexts, ["Its workt", "Answer."])
        XCTAssertEqual(session.items.last.map { if case .assistant = $0.kind { true } else { false } }, true)
    }

    // MARK: Client ids

    private let clientA = "3f2b8c1e-5a4d-4e6f-9b7a-1c2d3e4f5a6b"

    func testASteeredMessageIsNotSteeredQueuedOrStartedAgain() async {
        await type("first")
        let phone = ChatOrigin(client: "ios", ref: "phone-1")
        session.submit("from the phone", from: phone, clientID: clientA)
        await settle()
        XCTAssertEqual(steered, ["from the phone"])
        let again = session.submit("from the phone", from: phone, clientID: clientA)
        await settle()
        XCTAssertEqual(again, .duplicate(waiting: false))
        deliver.at(0)(.finished(error: nil))
        await settle()
        session.submit("from the phone", from: phone, clientID: clientA)
        await settle()
        XCTAssertEqual(steered, ["from the phone"])
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(userTexts.filter { $0 == "from the phone" }.count, 1)
    }

    func testAMessageThatWasNotSteeredStillRunsAtTheTurnEnd() async {
        for refused in [ACPBackend.SteerOutcome.notRunning, .failed("nope")] {
            setUpAgain()
            outcome = refused
            await type("first")
            session.submit("from the phone", from: ChatOrigin(client: "ios", ref: "phone-1"), clientID: clientA)
            await settle()
            deliver.at(0)(.finished(error: nil))
            await settle()
            XCTAssertEqual(turns.count, 2, "\(refused)")
            XCTAssertEqual(userTexts.filter { $0 == "from the phone" }.count, 1, "\(refused)")
        }
    }

    private func setUpAgain() {
        h = ChatHarness(); session = h.session
        turns = []; deliver = []; steered = []
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { [unowned self] turn, onEvent in turns.append(turn); deliver.append(onEvent) }
        session.steerRunner = { [unowned self] turn in steered.append(turn.prompt); return outcome }
    }
}
