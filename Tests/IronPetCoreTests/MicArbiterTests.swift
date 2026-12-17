import XCTest
@testable import IronPetCore

/// S25: voice mode and desktop mode never both hold the microphone.
@MainActor
final class MicArbiterTests: XCTestCase {
    private var ended: [MicArbiter.Owner] = []
    private lazy var arbiter = MicArbiter { [unowned self] in ended.append($0) }

    func testStartingDesktopModeEndsVoiceModesMic() async {
        arbiter.acquire(.voice)
        arbiter.acquire(.desktop)
        XCTAssertEqual(ended, [.voice])
        XCTAssertEqual(arbiter.owner, .desktop)
    }

    func testStartingVoiceModeEndsDesktopModesMic() async {
        arbiter.acquire(.desktop)
        arbiter.acquire(.voice)
        XCTAssertEqual(ended, [.desktop])
        XCTAssertEqual(arbiter.owner, .voice)
    }

    func testVoiceModeAloneIsUnchanged() async {
        arbiter.acquire(.voice)
        arbiter.acquire(.voice)
        arbiter.release(.voice)
        XCTAssertEqual(ended, [], "voice mode starting, pressing again and ending touches nobody else")
        XCTAssertNil(arbiter.owner)
    }

    func testAnOwnerThatAlreadyLetGoIsNotEndedAgain() async {
        arbiter.acquire(.desktop)
        arbiter.release(.desktop)
        arbiter.acquire(.voice)
        XCTAssertEqual(ended, [])
    }

    func testALateReleaseFromTheEndedOwnerDoesNotTakeTheMicBack() async {
        arbiter.acquire(.voice)
        arbiter.acquire(.desktop)
        arbiter.release(.voice)
        XCTAssertEqual(arbiter.owner, .desktop)
    }
}
