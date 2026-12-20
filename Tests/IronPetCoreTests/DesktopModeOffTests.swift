import XCTest
@testable import IronPetCore
@testable import IronPetKit

/// Why desktop mode turns off (S100 to S104). Tests are async because a synchronous test of a main-actor class crashes the Linux discovery.
@MainActor
final class DesktopModeOffTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 5_000)

    // S100
    func testEveryReasonHasATextAndTheUsersOwnOffsDoNotNotify() async {
        for reason in [DesktopModeOffReason.shortcut, .escTwice, .closeButton, .voiceModeStarted] {
            XCTAssertFalse(reason.notifies, "\(reason.tag) is the user's own off")
            XCTAssertFalse(reason.text.isEmpty)
        }
        let caused: [DesktopModeOffReason] = [
            .mainAgent, .call(apps: ["com.google.Chrome"]), .meeting, .lockedScreen, .voiceModeTookMicrophone, .settings,
            .recordingCancelled, .micFailed("no input"), .micStalled, .liveUnavailable,
        ]
        for reason in caused {
            XCTAssertTrue(reason.notifies, reason.tag)
            XCTAssertFalse(reason.text.isEmpty)
        }
        XCTAssertEqual(DesktopModeOffReason.mainAgent.text, "The main assistant closed the helper, so desktop mode is off.")
        XCTAssertEqual(DesktopModeOffReason.call(apps: ["com.google.Chrome"]).text,
                       "Google Chrome is using the microphone, so desktop mode turned off.")
        XCTAssertEqual(Set(caused.map(\.tag)).count, caused.count, "tags tell the reasons apart in the log")
    }

    func testTheLogLineHasTheTagAndTheAppsAndNoWords() async {
        XCTAssertEqual(DesktopModeOffReason.shortcut.logLine(), "Desktop mode off: shortcut")
        XCTAssertEqual(DesktopModeOffReason.call(apps: ["us.zoom.xos"]).logLine(), "Desktop mode off: call (Zoom)")
        XCTAssertEqual(DesktopModeOffReason.micFailed("no input").logLine(), "Desktop mode off: mic-failed (no input)")
        XCTAssertEqual(DesktopModeOffReason.meeting.logLine(detail: "recording"), "Desktop mode off: meeting (recording)")
    }

    func testAModeOffNoticeIsShownOnlyWhenTheUserDidNotCauseIt() async {
        XCTAssertNil(DesktopEndNotice.notice(for: .modeOff(.shortcut, taskRunning: false)))
        XCTAssertNil(DesktopEndNotice.notice(for: .modeOff(.closeButton, taskRunning: false)))
        let notice = DesktopEndNotice.notice(for: .modeOff(.lockedScreen, taskRunning: false))
        XCTAssertEqual(notice, DesktopEndNotice(text: "The screen is locked, so desktop mode turned off.",
                                                    spoken: "The screen is locked, so desktop mode turned off.", kind: .notice, closable: true))
    }

    // S101
    func testACallMustHoldTheMicrophoneForFourSecondsInARow() async {
        var watch = DesktopQuietWatch()
        let chrome = DesktopQuiet.call(apps: ["com.google.Chrome"])
        XCTAssertNil(watch.feed(chrome, at: t0))
        XCTAssertNil(watch.feed(nil, at: t0.addingTimeInterval(0.5)), "gone in the next poll")
        XCTAssertNil(watch.feed(chrome, at: t0.addingTimeInterval(1)))
        XCTAssertNil(watch.feed(chrome, at: t0.addingTimeInterval(4.5)), "the hold restarted at 1 s, so 3.5 s is not enough")
        XCTAssertEqual(watch.feed(chrome, at: t0.addingTimeInterval(5)), .call(apps: ["com.google.Chrome"]))
    }

    func testFourSecondsOfPollsEvery500MsTurnTheModeOffAtTheNinthPoll() async {
        var watch = DesktopQuietWatch()
        var result: DesktopModeOffReason?
        var polls = 0
        while result == nil, polls < 20 {
            result = watch.feed(.call(apps: ["us.zoom.xos"]), at: t0.addingTimeInterval(Double(polls) * 0.5))
            polls += 1
        }
        XCTAssertEqual(polls, 9, "the call shows from 0 s and the hold of 4 s is over at the ninth poll")
        XCTAssertEqual(result, .call(apps: ["us.zoom.xos"]))
    }

    func testAMeetingALockedScreenAndVoiceModeActOnTheFirstPoll() async {
        var watch = DesktopQuietWatch()
        XCTAssertEqual(watch.feed(.meeting, at: t0), .meeting)
        XCTAssertEqual(watch.feed(.lockedScreen, at: t0), .lockedScreen)
        XCTAssertEqual(watch.feed(.voiceMode, at: t0), .voiceModeTookMicrophone)
        XCTAssertNil(watch.feed(nil, at: t0))
    }

    // S104
    func testACallNamesTheAppByItsDisplayName() async {
        XCTAssertEqual(DesktopModeOffReason.call(bundleIDs: ["us.zoom.xos"]).text, "Zoom is using the microphone, so desktop mode turned off.")
        XCTAssertEqual(DesktopModeOffReason.call(bundleIDs: ["com.example.Unknown"]).text,
                       "com.example.Unknown is using the microphone, so desktop mode turned off.")
        XCTAssertEqual(DesktopModeOffReason.call(bundleIDs: ["us.zoom.xos", "com.google.Chrome"]).text,
                       "Google Chrome and Zoom are using the microphone, so desktop mode turned off.")
    }
}
