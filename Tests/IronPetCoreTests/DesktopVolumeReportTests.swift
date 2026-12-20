import XCTest
@testable import IronPetCore

final class DesktopVolumeReportTests: XCTestCase {
    private func v(_ level: Double, muted: Bool = false) -> DesktopOutputVolume { DesktopOutputVolume(level: level, muted: muted) }

    // S32
    func testTheLevelAfterAKeyIsTheRealOne() {
        var r = DesktopVolumeReport.text(action: .volumeDown, presses: 5, before: v(0.62), after: v(0.31))
        XCTAssertEqual(r.text, "Volume is 31% now (was 62%).")
        XCTAssertTrue(r.ok)
        r = DesktopVolumeReport.text(action: .volumeUp, presses: 1, before: v(0.5), after: v(0.5625))
        XCTAssertEqual(r.text, "Volume is 56% now (was 50%).")
    }

    func testAtTheEndOfTheRangeItSaysSoAndIsStillOk() {
        var r = DesktopVolumeReport.text(action: .volumeDown, presses: 1, before: v(0), after: v(0))
        XCTAssertEqual(r.text, "Volume is already at 0%.")
        XCTAssertTrue(r.ok)
        r = DesktopVolumeReport.text(action: .volumeUp, presses: 1, before: v(1), after: v(1))
        XCTAssertEqual(r.text, "Volume is already at 100%.")
        XCTAssertTrue(r.ok)
    }

    func testALevelThatDidNotMoveIsAnError() {
        let r = DesktopVolumeReport.text(action: .volumeDown, presses: 1, before: v(0.62), after: v(0.62))
        XCTAssertEqual(r.text, "The volume stayed at 62%. The key did not reach the system, or the output device ignores volume keys.")
        XCTAssertFalse(r.ok)
    }

    func testMute() {
        var r = DesktopVolumeReport.text(action: .mute, presses: 1, before: v(0.31), after: v(0.31, muted: true))
        XCTAssertEqual(r.text, "Sound is muted. The volume under it is 31%.")
        r = DesktopVolumeReport.text(action: .mute, presses: 1, before: v(0.31, muted: true), after: v(0.31))
        XCTAssertEqual(r.text, "Sound is on at 31%.")
        XCTAssertTrue(r.ok)
    }

    func testMuteThatChangesNothingIsAnError() {
        let r = DesktopVolumeReport.text(action: .mute, presses: 1, before: v(0.31), after: v(0.31))
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.text.contains("stayed"), r.text)
    }

    func testADeviceThatDoesNotReportIsAnUnknownLevelNotAnError() {
        var r = DesktopVolumeReport.text(action: .volumeDown, presses: 5, before: v(0.5), after: nil)
        XCTAssertEqual(r.text, "Pressed volume down 5 times. The output device does not report its volume, so the level is unknown.")
        XCTAssertTrue(r.ok)
        r = DesktopVolumeReport.text(action: .volumeUp, presses: 1, before: nil, after: nil)
        XCTAssertEqual(r.text, "Pressed volume up once. The output device does not report its volume, so the level is unknown.")
        r = DesktopVolumeReport.text(action: .volumeDown, presses: 1, before: nil, after: v(0.31))
        XCTAssertEqual(r.text, "Volume is 31% now.")
    }
}
