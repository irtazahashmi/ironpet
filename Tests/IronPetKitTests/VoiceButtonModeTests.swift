import XCTest
@testable import IronPetKit

final class VoiceButtonModeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        suite = "VoiceButtonModeTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws { defaults.removePersistentDomain(forName: suite) }

    func testFirstLaunchShowsDictate() {
        XCTAssertEqual(VoiceButtonMode.load(defaults), .dictate)
    }

    func testASwipeSwitchesWhenIdle() {
        XCTAssertEqual(VoiceButtonMode.dictate.switched(busy: false), .voiceMode)
        XCTAssertEqual(VoiceButtonMode.voiceMode.switched(busy: false), .dictate)
    }

    func testASwipeDoesNothingWhileRecordingOrInVoiceMode() {
        for mode in VoiceButtonMode.allCases { XCTAssertEqual(mode.switched(busy: true), mode) }
    }

    func testTheChosenModeSurvivesARestart() {
        VoiceButtonMode.voiceMode.save(defaults)
        XCTAssertEqual(VoiceButtonMode.load(defaults), .voiceMode)
        VoiceButtonMode.dictate.save(defaults)
        XCTAssertEqual(VoiceButtonMode.load(defaults), .dictate)
    }

    func testAnUnknownSavedValueFallsBackToDictate() {
        defaults.set("telepathy", forKey: VoiceButtonMode.defaultsKey)
        XCTAssertEqual(VoiceButtonMode.load(defaults), .dictate)
    }

    func testTheActionOffersTheOtherMode() {
        XCTAssertEqual(VoiceButtonMode.dictate.switchActionName, "Switch to voice mode")
        XCTAssertEqual(VoiceButtonMode.voiceMode.switchActionName, "Switch to dictation")
    }
}

final class HorizontalSwipeTrackerTests: XCTestCase {
    func testALongSidewaysGestureIsASwipe() {
        var tracker = HorizontalSwipeTracker()
        for _ in 0..<5 { tracker.add(dx: -10, dy: 1) }
        XCTAssertTrue(tracker.finish())
    }

    func testAShortOrVerticalGestureIsNot() {
        var tracker = HorizontalSwipeTracker()
        tracker.add(dx: 8, dy: 0)
        XCTAssertFalse(tracker.finish())
        tracker.add(dx: 40, dy: 60)
        XCTAssertFalse(tracker.finish())
    }

    func testFinishStartsTheNextGestureFromZero() {
        var tracker = HorizontalSwipeTracker()
        tracker.add(dx: 50, dy: 0)
        XCTAssertTrue(tracker.finish())
        XCTAssertFalse(tracker.finish())
    }
}
