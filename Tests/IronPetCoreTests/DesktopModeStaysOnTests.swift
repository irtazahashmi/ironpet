import XCTest
@testable import IronPetCore

/// Part AE: a task's end never turns desktop mode off, and the mode listens again once the agent is idle (S254 to S258).
/// Tests are async because a synchronous test of a main-actor class crashes the Linux discovery.
@MainActor
final class DesktopModeStaysOnTests: XCTestCase {
    // S254
    func testOnlyTheUsersReasonsAndThoseThatMakeListeningImpossibleMayTurnTheModeOff() async {
        let allowed: [DesktopModeOffReason] = [
            .shortcut, .escTwice, .closeButton, .mainAgent, .voiceModeStarted, .settings,
            .call(apps: []), .meeting, .lockedScreen, .voiceModeTookMicrophone, .micFailed("x"), .micStalled, .liveUnavailable,
        ]
        for reason in allowed { XCTAssertTrue(DesktopModeOffPolicy.allows(reason), reason.tag) }
        XCTAssertFalse(DesktopModeOffPolicy.allows(.recordingCancelled), "a dropped recording ends only the session")
    }

    func testNoTaskEndingIsAModeOffReason() async {
        let tags = Set([
            DesktopModeOffReason.shortcut, .escTwice, .closeButton, .mainAgent, .voiceModeStarted, .settings, .call(apps: []), .meeting,
            .lockedScreen, .voiceModeTookMicrophone, .micFailed("x"), .micStalled, .liveUnavailable, .recordingCancelled,
        ].map(\.tag))
        for ending in ["done", "fast-command", "check", "stall", "model-stalled", "money-limit", "no-progress", "esc", "stopped", "declined", "error"] {
            XCTAssertFalse(tags.contains(ending), "\(ending) is a task ending, not a reason to turn the mode off")
        }
    }

    // S256
    func testTheRuleWaitsForIdleInsteadOfGivingUp() async {
        XCTAssertEqual(DesktopListenAgain.next(modeOn: true, sessionOpen: false, followUpOpen: false, running: false), .startNow)
        XCTAssertEqual(DesktopListenAgain.next(modeOn: true, sessionOpen: false, followUpOpen: false, running: true), .waitForIdle)
        XCTAssertEqual(DesktopListenAgain.next(modeOn: true, sessionOpen: true, followUpOpen: false, running: false), .nothing)
        XCTAssertEqual(DesktopListenAgain.next(modeOn: true, sessionOpen: false, followUpOpen: true, running: false), .nothing)
        XCTAssertEqual(DesktopListenAgain.next(modeOn: false, sessionOpen: false, followUpOpen: false, running: false), .nothing)
        XCTAssertEqual(DesktopListenAgain.next(modeOn: false, sessionOpen: false, followUpOpen: false, running: true), .nothing)
    }

    // S255 at the level the controller drives: a fast-path end whose check keeps the agent busy for 1.2 s still listens again within 2 s.
    func testAFastPathEndWhoseCheckTakesOneSecondAndAHalfStartsListeningWithinTwoSeconds() async {
        var clock = 0.0
        let busyUntil = 1.2
        let started = await DesktopListenAgain.resolve(
            settle: 0.7, step: 0.1, limit: 60,
            state: { DesktopListenAgain.next(modeOn: true, sessionOpen: false, followUpOpen: false, running: clock < busyUntil) },
            sleep: { clock += $0 })
        XCTAssertTrue(started, "the old single check at 0.7 s found the agent running and gave up for good")
        XCTAssertLessThanOrEqual(clock, 2.0)
        XCTAssertGreaterThanOrEqual(clock, busyUntil)
    }

    func testItStopsWaitingWhenTheModeTurnsOffOrAnotherListenerOpens() async {
        var clock = 0.0
        let off = await DesktopListenAgain.resolve(
            settle: 0.7, step: 0.1, limit: 60,
            state: { DesktopListenAgain.next(modeOn: clock < 1, sessionOpen: false, followUpOpen: false, running: true) },
            sleep: { clock += $0 })
        XCTAssertFalse(off)
        var ticks = 0
        let open = await DesktopListenAgain.resolve(
            settle: 0, step: 0.1, limit: 60,
            state: { ticks += 1; return DesktopListenAgain.next(modeOn: true, sessionOpen: ticks > 3, followUpOpen: false, running: true) },
            sleep: { _ in })
        XCTAssertFalse(open)
    }

    func testItGivesUpAfterTheLimit() async {
        var clock = 0.0
        let started = await DesktopListenAgain.resolve(
            settle: 0, step: 1, limit: 5,
            state: { DesktopListenAgain.next(modeOn: true, sessionOpen: false, followUpOpen: false, running: true) },
            sleep: { clock += $0 })
        XCTAssertFalse(started)
        XCTAssertLessThanOrEqual(clock, 5)
    }

    // S258
    func testATextCountsAsShownOnlyOnceTheMarkerDrewIt() async {
        var throttle = DesktopStatusThrottle()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(throttle.offer("Listening", at: t0), "Listening")
        XCTAssertNil(throttle.shown, "offered is not drawn")
        XCTAssertEqual(throttle.offer("Listening", at: t0.addingTimeInterval(0.1)), "Listening", "not drawn yet, so it is offered again")
        throttle.markDrawn("Listening", at: t0.addingTimeInterval(0.2))
        XCTAssertEqual(throttle.shown, "Listening")
        XCTAssertNil(throttle.offer("Listening", at: t0.addingTimeInterval(0.3)))
        throttle.markHidden()
        XCTAssertNil(throttle.shown)
        XCTAssertEqual(throttle.offer("Listening", at: t0.addingTimeInterval(1)), "Listening", "the same text shows again after it was hidden")
    }

    func testTheMinimumShowTimeRunsFromWhenTheTextWasDrawn() async {
        var throttle = DesktopStatusThrottle()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(throttle.offer("Thinking", at: t0), "Thinking")
        throttle.markDrawn("Thinking", at: t0.addingTimeInterval(0.5))
        XCTAssertNil(throttle.offer("Checking", at: t0.addingTimeInterval(0.8)))
        XCTAssertEqual(throttle.due(at: t0.addingTimeInterval(1.1)), "Checking")
        XCTAssertEqual(throttle.shown, "Thinking", "the due text is not shown until it is drawn")
    }

    // S259: the label shows from the first frame the ring appears.
    func testListeningIsOfferedInTheUpdateThatDrawsTheRing() async {
        XCTAssertTrue(DesktopStatusLabel.offersListeningWithRing(modeOn: true, ringWasOn: false, ringIsOn: true, running: false, cardHolding: false))
        XCTAssertFalse(DesktopStatusLabel.offersListeningWithRing(modeOn: true, ringWasOn: true, ringIsOn: true, running: false, cardHolding: false), "only the ring's first frame")
        XCTAssertFalse(DesktopStatusLabel.offersListeningWithRing(modeOn: false, ringWasOn: false, ringIsOn: true, running: false, cardHolding: false))
        XCTAssertFalse(DesktopStatusLabel.offersListeningWithRing(modeOn: true, ringWasOn: false, ringIsOn: true, running: true, cardHolding: false))
        XCTAssertFalse(DesktopStatusLabel.offersListeningWithRing(modeOn: true, ringWasOn: false, ringIsOn: true, running: false, cardHolding: true))
        XCTAssertEqual(DesktopStatusLabel.text(for: .listening), "Listening")
    }
}
