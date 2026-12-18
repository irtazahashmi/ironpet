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

    // S259: the label shows from the first frame the ring appears. The model of S290 has no memory of a first frame, so it holds for any ring.
    func testListeningShowsWheneverTheRingShowsWithTheModeOn() async {
        XCTAssertEqual(DesktopStatusModel.make(look: .listening, step: nil, modeOn: true, setting: true), "Listening")
        XCTAssertNil(DesktopStatusModel.make(look: .listening, step: nil, modeOn: false, setting: true))
        XCTAssertEqual(DesktopStatusLabel.text(for: .listening), "Listening")
    }
}
