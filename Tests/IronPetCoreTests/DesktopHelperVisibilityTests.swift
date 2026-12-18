import XCTest
@testable import IronPetCore

/// Turning desktop mode off hides the flame and its label for every reason (S282, S283).
final class DesktopHelperVisibilityTests: XCTestCase {
    private let reasons: [DesktopModeOffReason] = [
        .shortcut, .escTwice, .closeButton, .mainAgent, .voiceModeStarted, .settings, .call(apps: ["com.google.Chrome"]), .meeting,
        .lockedScreen, .voiceModeTookMicrophone, .recordingCancelled, .micFailed("x"), .micStalled, .liveUnavailable,
    ]

    func testWithTheModeOffNoReasonShowsAFlameOrALabel() {
        for reason in reasons {
            for running in [false, true] {
                let result = DesktopHelperVisibility.make(modeOn: false, taskRunning: running, offReason: reason)
                XCTAssertFalse(result.flame, "\(reason.tag) running \(running)")
                XCTAssertFalse(result.label, "\(reason.tag) running \(running)")
                XCTAssertNil(result.labelText, "\(reason.tag) running \(running)")
            }
        }
    }

    func testTheOffNoticeIsTheReasonsTextOrTheStoppedLine() {
        XCTAssertEqual(DesktopHelperVisibility.make(modeOn: false, taskRunning: false, offReason: .mainAgent).bubble,
                       DesktopModeOffReason.mainAgent.text)
        XCTAssertEqual(DesktopHelperVisibility.make(modeOn: false, taskRunning: true, offReason: .meeting).bubble,
                       DesktopModeOffReason.meeting.text)
        XCTAssertEqual(DesktopHelperVisibility.make(modeOn: false, taskRunning: true, offReason: .shortcut).bubble,
                       "Stopped: desktop mode turned off.")
        XCTAssertNil(DesktopHelperVisibility.make(modeOn: false, taskRunning: false, offReason: .shortcut).bubble)
        XCTAssertNil(DesktopHelperVisibility.make(modeOn: false, taskRunning: false, offReason: .closeButton).bubble)
        XCTAssertNil(DesktopHelperVisibility.make(modeOn: false, taskRunning: false, offReason: nil).bubble)
    }

    func testWithTheModeOnTheFlameShowsAndANoticeStaysByIt() {
        let result = DesktopHelperVisibility.make(modeOn: true, taskRunning: false, offReason: nil, notice: "Stopped with the x.")
        XCTAssertTrue(result.flame)
        XCTAssertEqual(result.bubble, "Stopped with the x.")
        XCTAssertNil(result.labelText, "the words come from DesktopStatusModel")
    }

    /// The label model already draws nothing for a mode that is off, so the controller must clear what was drawn before (S283).
    func testTheStatusModelHasNoTextWithTheModeOff() {
        for look in [DesktopAvatarLook.listening, .thinking, .done, .stopped, .failed] {
            XCTAssertNil(DesktopStatusModel.make(look: look, step: .ended(.modeOff(.shortcut, taskRunning: false), check: .notRun), modeOn: false, setting: true))
        }
    }
}
