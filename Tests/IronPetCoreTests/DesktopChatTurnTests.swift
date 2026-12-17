import XCTest
@testable import IronPetCore

@MainActor
final class DesktopChatTurnTests: XCTestCase {
    private func state(recording: Bool = false, _ listening: DesktopChatTurn.Listening = .none, running: Bool = false) -> DesktopChatTurn.State {
        DesktopChatTurn.State(recording: recording, listening: listening, running: running)
    }

    // MARK: S1

    func testAVoiceSessionThatOnlyListensIsPutAsideAndTheTaskRuns() {
        XCTAssertEqual(DesktopChatTurn.decide(state(.waiting)), .runReplacingSession)
    }

    func testNothingOpenRunsAtOnce() {
        XCTAssertEqual(DesktopChatTurn.decide(state()), .run)
    }

    func testWordsBeingSaidAreNeverDropped() {
        XCTAssertEqual(DesktopChatTurn.decide(state(.talking)), .wait)
        XCTAssertEqual(DesktopChatTurn.decide(state(recording: true)), .wait)
        XCTAssertEqual(DesktopChatTurn.decide(state(.waiting, running: true)), .wait)
    }

    // MARK: S2

    private final class Clock {
        var time = Date(timeIntervalSince1970: 1_000)
        var sleeps = 0
    }

    func testItWaitsForTheTurnAndThenRuns() async {
        let clock = Clock()
        var current = state(.talking)
        let decision = await DesktopChatTurn.wait(state: { current }, now: { clock.time }, sleep: {
            clock.time.addTimeInterval($0)
            clock.sleeps += 1
            if clock.sleeps == 8 { current = state() }
        })
        XCTAssertEqual(decision, .run)
        XCTAssertEqual(clock.sleeps, 8)
    }

    func testItGivesUpAfterThirtySeconds() async {
        let clock = Clock()
        let decision = await DesktopChatTurn.wait(state: { self.state(running: true) }, now: { clock.time }, sleep: { clock.time.addTimeInterval($0) })
        XCTAssertNil(decision)
        XCTAssertEqual(clock.time.timeIntervalSince1970, 1_030, accuracy: 0.5)
    }

    func testCancellingTheCallEndsTheWait() async {
        let clock = Clock()
        let task = Task { @MainActor in
            await DesktopChatTurn.wait(state: { self.state(running: true) }, now: { clock.time }, sleep: { _ in await Task.yield() })
        }
        task.cancel()
        let decision = await task.value
        XCTAssertNil(decision)
    }

    // MARK: S3

    func testTheSummaryOfATaskFromTheChatIsNotReadAloud() {
        var result = DesktopAgentResult(kind: .done, path: "model", summary: "Opened the invoice.")
        XCTAssertEqual(DesktopSpeechPolicy.line(for: result, speakReplies: true), "Opened the invoice.")
        result.startedByChat = true
        XCTAssertNil(DesktopSpeechPolicy.line(for: result, speakReplies: true))
        result.kind = .failed
        XCTAssertNil(DesktopSpeechPolicy.line(for: result, speakReplies: true))
    }

    func testAQuestionBeforeASendIsStillAskedAloud() {
        XCTAssertEqual(DesktopSpeechPolicy.question("Send it to Ana?", speakReplies: true), "Send it to Ana?")
    }

    // MARK: S5

    func testAStoppedTaskComesBackToTheMainAgentAsAnError() {
        let result = DesktopAgentResult(kind: .stopped, path: "model", summary: "Stopped.", actions: ["open_app"], startedByChat: true)
        guard case .failure(let failure) = DesktopAPI.outcome(result) else { return XCTFail("a stop is an error") }
        XCTAssertTrue(failure.message.contains("stopped"))
    }

    // MARK: S6

    func testTheModeListensAgainWhenTheTaskEndedAndNothingHoldsTheMicrophone() {
        XCTAssertTrue(DesktopChatTurn.listensAgain(modeListens: true, sessionOpen: false, followUpOpen: false, running: false))
        XCTAssertFalse(DesktopChatTurn.listensAgain(modeListens: true, sessionOpen: false, followUpOpen: true, running: false), "the follow-up listener already holds it")
        XCTAssertFalse(DesktopChatTurn.listensAgain(modeListens: true, sessionOpen: false, followUpOpen: false, running: true))
        XCTAssertFalse(DesktopChatTurn.listensAgain(modeListens: false, sessionOpen: false, followUpOpen: false, running: false))
    }

    // MARK: S5 and S6 on the ending

    private func ending(_ kind: DesktopAgentResult.Kind, listened: Bool = true, replaced: Bool = true) -> DesktopChatTurn.Ending {
        DesktopChatTurn.ending(of: DesktopAgentResult(kind: kind, path: "model", summary: "text", actions: ["open_app"]),
                               modeListened: listened, replacedSession: replaced, speakReplies: true)
    }

    func testStopAndEscGiveTheMainAgentAStoppedErrorAndTheModeListensAgain() {
        let ending = ending(.stopped)
        guard case .failure(let failure) = ending.told else { return XCTFail("a stop is an error") }
        XCTAssertTrue(failure.message.contains("stopped"))
        XCTAssertTrue(ending.microphoneOpen)
        XCTAssertTrue(ending.reopensSession)
    }

    func testRefusalAndFailureAreErrorsToo() {
        for kind in [DesktopAgentResult.Kind.declined, .failed] {
            guard case .failure = ending(kind).told else { return XCTFail("\(kind) is an error") }
        }
    }

    func testANormalEndLeavesTheMicrophoneAsItWasAndTheDesktopAgentSilent() {
        let listening = ending(.done)
        guard case .success = listening.told else { return XCTFail("done is a success") }
        XCTAssertTrue(listening.microphoneOpen)
        XCTAssertNil(listening.spoken, "the chat's voice reads the main agent's reply")
        XCTAssertTrue(listening.result.startedByChat)
        let off = ending(.done, listened: false, replaced: false)
        XCTAssertFalse(off.microphoneOpen)
        XCTAssertFalse(off.reopensSession)
        XCTAssertNil(off.spoken)
    }

    func testNothingIsSpokenForAnyEnding() {
        for kind: DesktopAgentResult.Kind in [.done, .failed, .stopped, .declined, .ignored] { XCTAssertNil(ending(kind).spoken) }
    }
}
