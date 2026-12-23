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

    func testACallTurnsTheModeOffAndItStaysOffAfterwards() async {
        var mode = DesktopMode()
        XCTAssertEqual(mode.quiet("a call"), .none, "off means nothing to turn off")
        mode.turnOn()
        XCTAssertEqual(mode.quiet(nil), .none)
        XCTAssertTrue(mode.isOn)
        XCTAssertEqual(mode.quiet("a call"), .off("a call"))
        XCTAssertFalse(mode.isOn)
        XCTAssertFalse(mode.listens)
        XCTAssertEqual(mode.quiet(nil), .none, "the end of the call does not turn it back on")
        XCTAssertFalse(mode.isOn)
        mode.turnOn()
        XCTAssertEqual(mode.quiet("a meeting recording"), .off("a meeting recording"))
        mode.turnOn()
        XCTAssertEqual(mode.quiet("a locked screen"), .off("a locked screen"))
    }

    /// S101, the proof of the cause: the app polls the microphone every 0.5 s and today's rule turns the mode off on the first poll
    /// that names a call, so any app that holds the input for one poll ends desktop mode.
    func testTodaysRuleTurnsTheModeOffOnTheFirstPollThatSeesACall() async {
        var mode = DesktopMode()
        mode.turnOn()
        let polls: [String?] = [nil, nil, "a call", nil, nil]
        var offAt: Int?
        for (index, reason) in polls.enumerated() where offAt == nil {
            if case .off = mode.quiet(reason) { offAt = index }
        }
        XCTAssertEqual(offAt, 2, "one poll that sees an app holding the microphone is enough, which is the bug")
        XCTAssertFalse(mode.isOn)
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

    func testAnOldConfigWithSpeakRepliesStillLoadsAndTheKeyIsNowTheSwitch() async throws {
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true,"speakReplies":true}"#.utf8))
        XCTAssertTrue(old.enabled)
        XCTAssertTrue(old.speakReplies, "part AG: the key is the Speak replies switch")
        let off = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"speakReplies":false}"#.utf8))
        XCTAssertEqual(off, Config.DesktopControl())
        let encoded = String(decoding: try JSONEncoder().encode(Config.DesktopControl()), as: UTF8.self)
        XCTAssertTrue(encoded.contains("\"speakReplies\":false"))
    }

    func testThePromptSaysToTakeTheFastestRouteFirst() async {
        XCTAssertTrue(DesktopAgentPrompt.system.contains("Take the fastest route first: a key shortcut, open_url, open_app or a menu command"))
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

    func testTryAgainStopsBeingACommandOnceTheFailedLookIsGone() async {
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

    func testAFillerDoesNotStopTheVoice() async {
        makeAgent()
        var stopped = 0
        agent.onBargeIn = { stopped += 1 }
        agent.echo.began("The harbour walk is on Sunday")
        for filler in ["um", "Uh.", "ähm", "hmm"] {
            XCTAssertEqual(agent.hear(filler), .ignored)
        }
        XCTAssertEqual(stopped, 0)
    }

    func testTryAgainWorksOnlyWhileTheFailedLookShows() async {
        makeAgent()
        XCTAssertEqual(agent.hear("try again"), .request("try again"), "a normal sentence in any other state")
        agent.retryActive = true
        XCTAssertEqual(agent.hear("try again"), .retry)
        XCTAssertEqual(agent.hear("Try again please."), .retry)
        XCTAssertEqual(agent.hear("retry"), .retry)
        XCTAssertEqual(agent.hear("try again with Safari"), .request("try again with Safari"), "more words are a new request")
        XCTAssertEqual(DesktopInterrupt.classify("try again"), .none)
    }

    func testAFailureCardAndTheFailedLookKeepTheVoiceRetryAvailable() async {
        // The controller sets `retryActive` while the Failed look shows, so the spoken "try again" stays a command for the card's 6 s.
        XCTAssertEqual(DesktopAvatarHold.seconds(.failed), 6)
        XCTAssertEqual(DesktopAvatarLook.look(presence: .failed, agentThinking: false, result: .failed, modeOn: true, micOpen: true), .failed)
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
