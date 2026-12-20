import XCTest
@testable import IronPetCore

/// S106 and S107: the microphone watchdog and the missing-helper check.
@MainActor
final class DesktopMicWatchdogTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 5_000)

    func testSamplesKeepTheWatchdogQuiet() async {
        var dog = DesktopMicWatchdog()
        for step in 1...30 {
            let now = t0.addingTimeInterval(Double(step) * 0.5)
            XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: now, at: now), .ok)
        }
    }

    func testSilenceRestartsOnceAndThenFails() async {
        var dog = DesktopMicWatchdog()
        let last = t0.addingTimeInterval(1)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: last, at: last.addingTimeInterval(2.0)), .ok)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: last, at: last.addingTimeInterval(2.2)), .restart)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: last, at: last.addingTimeInterval(3)), .ok, "the restart gets its own 2.1 s")
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: last, at: last.addingTimeInterval(4.4)), .fail)
    }

    func testSamplesAfterARestartResetTheCounter() async {
        var dog = DesktopMicWatchdog()
        let last = t0
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: last, at: t0.addingTimeInterval(3)), .restart)
        let back = t0.addingTimeInterval(3.5)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: back, at: back), .ok)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: back, at: back.addingTimeInterval(2.2)), .restart, "a new silence restarts again")
    }

    func testAMicrophoneThatNeverDeliversIsCountedFromItsStart() async {
        var dog = DesktopMicWatchdog()
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: nil, at: t0.addingTimeInterval(1)), .ok)
        XCTAssertEqual(dog.check(open: true, openedAt: t0, lastSample: nil, at: t0.addingTimeInterval(2.2)), .restart)
    }

    func testAClosedMicrophoneIsAlwaysOk() async {
        var dog = DesktopMicWatchdog()
        XCTAssertEqual(dog.check(open: false, openedAt: nil, lastSample: nil, at: t0.addingTimeInterval(100)), .ok)
    }

    func testTheFlameIsMissingOnlyWithTheModeOnAndNothingExplainingIt() async {
        XCTAssertTrue(DesktopHelperInvariant.missing(modeOn: true, dismissed: false, avatarVisible: false, leaving: false))
        XCTAssertFalse(DesktopHelperInvariant.missing(modeOn: false, dismissed: false, avatarVisible: false, leaving: false))
        XCTAssertFalse(DesktopHelperInvariant.missing(modeOn: true, dismissed: true, avatarVisible: false, leaving: false))
        XCTAssertFalse(DesktopHelperInvariant.missing(modeOn: true, dismissed: false, avatarVisible: true, leaving: false))
        XCTAssertFalse(DesktopHelperInvariant.missing(modeOn: true, dismissed: false, avatarVisible: false, leaving: true))
    }
}
