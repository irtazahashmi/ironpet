import XCTest
@testable import IronPetCore

/// Part AM: the caps on every wait, the watchdog, the toggle guard and the rule for a fresh frame (S321, S322, S325, S333, S358, S361).
final class DesktopStepGuardTests: XCTestCase {
    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    // MARK: S321, the deadline

    func testRaceGivesTheValueOfWorkThatFinishesInTime() async {
        let value = await DesktopStepDeadline.race(cap: 1) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testRaceAbandonsWorkThatNeverReturns() async {
        let started = Date()
        let value: Int? = await DesktopStepDeadline.race(cap: 0.1) {
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            return 1
        }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the cap ends the wait, not the work")
    }

    func testTheCapsAreTheOnesOfTheBrief() {
        let caps = DesktopStepDeadline()
        XCTAssertEqual([caps.settle, caps.frontState, caps.tree, caps.picture, caps.tool], [2, 4, 4, 5, 30])
    }

    // MARK: S322, the watchdog

    func testAStepWithNoPulseForTheSilenceIsHungAndNamesItself() async {
        let dog = DesktopStepWatchdog(silence: 0.15, poll: 0.02)
        dog.pulse(DesktopStepWatchdog.takingTheScreen)
        let outcome = await dog.guarding { () -> Int in
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            return 1
        }
        guard case .hung(let step) = outcome else { return XCTFail("a silent step must be hung") }
        XCTAssertEqual(step, "taking the screen")
    }

    func testWorkThatPulsesIsNotHungAndFinishedWorkGivesItsValue() async {
        let dog = DesktopStepWatchdog(silence: 0.2, poll: 0.02)
        let outcome = await dog.guarding { () -> String in
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 60_000_000)
                dog.pulse("running press")
            }
            return "done"
        }
        guard case .value(let text) = outcome else { return XCTFail("pulses keep the step alive") }
        XCTAssertEqual(text, "done")
    }

    func testAModelRequestInFlightIsTheStallGuardsWaitNotTheWatchdogs() {
        XCTAssertFalse(DesktopStepWatchdog.isHung(lastPulse: t0, now: t0.addingTimeInterval(60), silence: 20, requestInFlight: true))
        XCTAssertTrue(DesktopStepWatchdog.isHung(lastPulse: t0, now: t0.addingTimeInterval(20), silence: 20, requestInFlight: false))
        XCTAssertFalse(DesktopStepWatchdog.isHung(lastPulse: t0, now: t0.addingTimeInterval(19.9), silence: 20, requestInFlight: false))
        XCTAssertEqual(DesktopStepWatchdog.stepSilence, 20)
    }

    // MARK: S333, the gate

    func testAGateThatIsNeverReleasedGivesUpAtItsLimit() async {
        let gate = DesktopActionGate(limit: 0.15)
        let started = Date()
        let released = await gate.wait()
        XCTAssertFalse(released)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAReleasedGateStillReturnsTrueAndTheLimitIsFiveSeconds() async {
        let gate = DesktopActionGate()
        gate.release()
        let released = await gate.wait()
        XCTAssertTrue(released)
        XCTAssertEqual(DesktopActionGate.defaultLimit, 5)
    }

    // MARK: S325 and S361, the toggle guard

    func testTheSecondPressOfAToggleWithinAMinuteIsRefusedOnceThenRuns() {
        var guardrail = DesktopToggleGuard()
        let pause = call("press", ["id": 4])
        XCTAssertNil(guardrail.check(pause, label: "Pause", at: t0))
        guardrail.noteRan(pause, label: "Pause", at: t0)
        let again = guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(4))
        XCTAssertEqual(again, DesktopToggleGuard.refusal)
        XCTAssertNil(guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(5)), "the same call after the refusal runs")
    }

    func testThe2213SequencePauseThenPlayPauseKeyThenPauseAgain() {
        var guardrail = DesktopToggleGuard()
        let pause = call("press", ["id": 4]), key = call("system_key", ["name": "play_pause"])
        XCTAssertNil(guardrail.check(pause, label: "Pause", at: t0))
        guardrail.noteRan(pause, label: "Pause", at: t0)
        XCTAssertEqual(guardrail.check(key, label: "", at: t0.addingTimeInterval(3)), DesktopToggleGuard.mediaRefusal)
        XCTAssertEqual(guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(7)), DesktopToggleGuard.refusal,
                       "a second press of the same label within 60 s is refused too")
    }

    func testPlayThenPauseThenPlayPauseRefusesThePauseAndTheKey() {
        var guardrail = DesktopToggleGuard()
        let play = call("press", ["id": 3]), pause = call("press", ["id": 4]), key = call("system_key", ["name": "play_pause"])
        XCTAssertNil(guardrail.check(play, label: "Play", at: t0))
        guardrail.noteRan(play, label: "Play", at: t0)
        XCTAssertNotNil(guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(5)))
        XCTAssertNotNil(guardrail.check(key, label: "", at: t0.addingTimeInterval(9)))
    }

    func testAToggleAfterAMinuteOrAfterTheUserSpokeOrOutsideTheFamilyIsNotRefused() {
        var guardrail = DesktopToggleGuard()
        let pause = call("press", ["id": 4])
        guardrail.noteRan(pause, label: "Pause", at: t0)
        XCTAssertNil(guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(61)))
        guardrail.noteRan(pause, label: "Pause", at: t0.addingTimeInterval(61))
        guardrail.userSpoke()
        XCTAssertNil(guardrail.check(pause, label: "Pause", at: t0.addingTimeInterval(62)))
        XCTAssertNil(guardrail.check(call("press", ["id": 9]), label: "Submit review", at: t0.addingTimeInterval(63)))
        XCTAssertNil(guardrail.check(call("system_key", ["name": "volume_up"]), label: "", at: t0.addingTimeInterval(64)))
    }

    func testAShortcutHintAfterTheLabelStillCountsAsTheLabel() {
        XCTAssertEqual(DesktopToggleGuard.normalised("Pause (k)"), "pause")
        XCTAssertEqual(DesktopToggleGuard.normalised(" Play/Pause "), "play/pause")
    }

    func testThePromptAndTheSystemKeyTextCarryTheWordsOfS326AndS362() {
        let system = DesktopAgentPrompt.system
        XCTAssertTrue(system.contains("- Play, Pause and play_pause are toggles: a player's button shows the action it will do, so Pause means it is playing now. Before you press one, look at the current screen. Press it once per request; after it, check the screen, do not press it again to check."))
        XCTAssertTrue(system.contains("- play_pause toggles. After pressing Pause or Play, do not press play_pause; look at the next screen first."))
        let key = DesktopAgentTools.all.first { $0.name == "system_key" }?.description ?? ""
        XCTAssertTrue(key.contains("play_pause, next and previous act on what is playing now; check the screen first, and do not press play_pause to verify."))
        XCTAssertTrue(key.contains("play_pause toggles: never use it right after pressing a Play or Pause button."))
    }

    // MARK: S358, the fresh frame

    func testAFrameOlderThanTheActionIsNotFresh() {
        XCTAssertFalse(DesktopFrameStamp.isFresh(capturedAt: t0, actionEnd: t0.addingTimeInterval(0.2)))
        XCTAssertTrue(DesktopFrameStamp.isFresh(capturedAt: t0.addingTimeInterval(0.3), actionEnd: t0.addingTimeInterval(0.2)))
        XCTAssertTrue(DesktopFrameStamp.isFresh(capturedAt: nil, actionEnd: t0), "a feed that cannot stamp is trusted")
        XCTAssertTrue(DesktopFrameStamp.isFresh(capturedAt: t0, actionEnd: nil), "no action, nothing to be older than")
    }

    func testTheActionClockKeepsTheLatestEnd() {
        let clock = DesktopActionClock()
        XCTAssertNil(clock.lastActionEnd)
        clock.mark(t0.addingTimeInterval(5))
        clock.mark(t0)
        XCTAssertEqual(clock.lastActionEnd, t0.addingTimeInterval(5))
        clock.reset()
        XCTAssertNil(clock.lastActionEnd)
    }
}
