import XCTest
@testable import IronPetCore

/// Desktop mode (S21, S42 to S46), speaking (S20), the agent's own voice (S22, S23) and "try again" (carried into part 3).
@MainActor
final class DesktopModeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    func testTheModeHasNoIdleTimeout() async {
        var mode = DesktopMode()
        mode.turnOn()
        XCTAssertTrue(mode.listens)
        var window = DesktopMicWindow()
        window.persistent = true
        window.runStarted()
        window.runEnded(at: t0)
        XCTAssertTrue(window.isOpen(at: t0.addingTimeInterval(3_600)), "an hour after the last request the mic is still open")
        window.close()
        XCTAssertFalse(window.isOpen(at: t0))
    }

    func testAMicWindowWithoutTheModeStillClosesAfterTheGrace() async {
        var window = DesktopMicWindow()
        window.runStarted()
        window.runEnded(at: t0)
        XCTAssertFalse(window.isOpen(at: t0.addingTimeInterval(DesktopMicWindow.grace + 1)))
    }

    func testACallClosesTheMicAndTheModeResumesByItself() async {
        var mode = DesktopMode()
        XCTAssertEqual(mode.quiet("a call"), .none, "off means nothing to suspend")
        mode.turnOn()
        XCTAssertEqual(mode.quiet("a call"), .suspended("a call"))
        XCTAssertFalse(mode.listens)
        XCTAssertTrue(mode.isOn, "still on, only quiet")
        XCTAssertEqual(mode.quiet("a call"), .none)
        XCTAssertEqual(mode.quiet(nil), .resumed)
        XCTAssertTrue(mode.listens)
    }

    func testOneEscStopsTheTaskAndTwoTurnTheModeOff() async {
        var mode = DesktopMode()
        mode.turnOn()
        XCTAssertEqual(mode.esc(at: t0), .stopTask)
        XCTAssertTrue(mode.isOn)
        XCTAssertEqual(mode.esc(at: t0.addingTimeInterval(DesktopMode.escWindow + 1)), .stopTask, "too late to count as the second one")
        XCTAssertEqual(mode.esc(at: t0.addingTimeInterval(DesktopMode.escWindow + 1.5)), .off)
        XCTAssertFalse(mode.isOn)
    }

    func testOnlyAReplyThatIsNotAFastPathActionIsSpoken() async {
        let done = DesktopAgentResult(kind: .done, path: "claude-haiku", summary: "Harbour walk is on Sunday.")
        XCTAssertEqual(DesktopSpeechPolicy.line(for: done, speakReplies: true), "Harbour walk is on Sunday.")
        XCTAssertNil(DesktopSpeechPolicy.line(for: done, speakReplies: false), "the setting off keeps it silent")
        let fast = DesktopAgentResult(kind: .done, path: "fast path, no model call", summary: "Done.")
        XCTAssertNil(DesktopSpeechPolicy.line(for: fast, speakReplies: true), "scroll, new tab and back stay silent")
        let failed = DesktopAgentResult(kind: .failed, path: "error", summary: "I couldn't find the Send button.")
        XCTAssertEqual(DesktopSpeechPolicy.line(for: failed, speakReplies: true), "I couldn't find the Send button.")
        XCTAssertNil(DesktopSpeechPolicy.line(for: DesktopAgentResult(kind: .stopped, path: "stopped", summary: "Stopped."), speakReplies: true))
        XCTAssertEqual(DesktopSpeechPolicy.question("Send this to Nora?", speakReplies: true), "Send this to Nora?")
        XCTAssertNil(DesktopSpeechPolicy.question("Send this to Nora?", speakReplies: false))
        XCTAssertTrue(Config().desktopControl.speakReplies, "default on")
    }

    func testTheSettingKeepsItsDefaultInAnOldConfig() async throws {
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertTrue(old.speakReplies)
        let off = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"speakReplies":false}"#.utf8))
        XCTAssertFalse(off.speakReplies)
    }

    // MARK: The agent's own voice

    func testTheAgentDoesNotHearItselfButHearsTheUser() async {
        let guardrail = DesktopEchoGuard()
        guardrail.began("Harbour walk is on Sunday at ten", at: t0)
        XCTAssertTrue(guardrail.isEcho("harbour walk is on sunday", at: t0), "its own words through the speakers")
        XCTAssertFalse(guardrail.isEcho("no open Calendar instead", at: t0), "the user talking over it")
        guardrail.ended(at: t0)
        XCTAssertTrue(guardrail.isEcho("walk is on Sunday", at: t0.addingTimeInterval(1)), "the tail of its voice")
        XCTAssertFalse(guardrail.isEcho("walk is on Sunday", at: t0.addingTimeInterval(DesktopEchoGuard.tail + DesktopEchoGuard.lag + 1)), "long after, the same words are the user's")
    }

    func testTheEchoWindowCoversTheSpeechAndItsTail() async {
        let guardrail = DesktopEchoGuard()
        XCTAssertFalse(guardrail.isActive(at: t0))
        guardrail.began("Wait, which one", at: t0)
        XCTAssertTrue(guardrail.isActive(at: t0))
        guardrail.ended(at: t0)
        XCTAssertTrue(guardrail.isActive(at: t0.addingTimeInterval(1)))
        XCTAssertFalse(guardrail.isActive(at: t0.addingTimeInterval(DesktopEchoGuard.tail + 1)))
    }

    func testAnEarlierLineDoesNotWidenWhatEchoesTheNextOne() async {
        let guardrail = DesktopEchoGuard()
        guardrail.began("Harbour walk is on Sunday", at: t0)
        guardrail.ended(at: t0.addingTimeInterval(2))
        let later = t0.addingTimeInterval(10)
        guardrail.began("The file is saved", at: later)
        XCTAssertFalse(guardrail.isEcho("harbour walk sunday", at: later.addingTimeInterval(1)), "words of a line that ended long ago are the user's now")
        XCTAssertTrue(guardrail.isEcho("the file is saved", at: later.addingTimeInterval(1)))
    }

    func testTryAgainStopsBeingACommandOnceTheCapsuleIsGone() async {
        makeAgent()
        agent.retryActive = true
        XCTAssertEqual(agent.hear("try again"), .retry)
        agent.retryActive = false
        XCTAssertEqual(agent.hear("try again"), .request("try again"))
    }

    private var screen: FakeScreen!
    private var agent: DesktopAgent!

    private func makeAgent() {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
    }

    func testItsOwnQuestionIsNeverAnsweredByItsOwnVoice() async {
        makeAgent()
        agent.echo.began("Send this to Nora? Say yes or no.")
        XCTAssertEqual(agent.hear("yes or no"), .ignored)
    }

    func testTalkingOverTheVoiceStopsIt() async {
        makeAgent()
        var stopped = 0
        agent.onBargeIn = { stopped += 1 }
        agent.echo.began("The harbour walk is on Sunday")
        XCTAssertEqual(agent.hear("no open Calendar instead"), .request("no open Calendar instead"))
        XCTAssertEqual(stopped, 1)
        stopped = 0
        XCTAssertEqual(agent.hear("harbour walk is on Sunday"), .ignored, "its own words do not stop it")
        XCTAssertEqual(stopped, 0)
    }

    func testTryAgainWorksOnlyWhileTheFailedCapsuleShows() async {
        makeAgent()
        XCTAssertEqual(agent.hear("try again"), .request("try again"), "a normal sentence in any other state")
        agent.retryActive = true
        XCTAssertEqual(agent.hear("try again"), .retry)
        XCTAssertEqual(agent.hear("Try again please."), .retry)
        XCTAssertEqual(agent.hear("retry"), .retry)
        XCTAssertEqual(agent.hear("try again with Safari"), .request("try again with Safari"), "more words are a new request")
        XCTAssertEqual(DesktopInterrupt.classify("try again"), .none)
    }

    func testTheFailedCapsuleOffersTheVoiceRetry() async {
        let failed = DesktopCapsule.make(presence: .failed, title: "I couldn't find the Send button", micOpen: true, canRetry: true)
        XCTAssertEqual(failed.micRow, "or say try again")
        XCTAssertEqual(failed.buttons.map(\.title), ["Try again", "Close"])
        let noRetry = DesktopCapsule.make(presence: .failed, title: "x", micOpen: true, canRetry: false)
        XCTAssertNotEqual(noRetry.micRow, "or say try again")
    }

    // MARK: A locked Mac

    func testALockedMacIsAnsweredPlainlyBeforeAnythingIsRead() async {
        makeAgent()
        agent.locked = { true }
        agent.makeProvider = { XCTFail("no model is asked"); return nil }
        let result = await agent.run(transcript: "open Calendar", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, "The Mac is locked, so I cannot see or use the screen.")
        XCTAssertTrue(screen.performed.isEmpty)
    }
}
