@testable import IronPetKit
import XCTest
@testable import IronPetCore

final class ScreenStepTests: XCTestCase {
    func testScreenIsAnImplementedStepBetweenVoiceAndAboutYou() {
        XCTAssertEqual(OnboardingStep.implemented, [.welcome, .agent, .apps, .voice, .screen, .aboutYou, .pet, .openAtLogin, .ready])
        XCTAssertTrue(OnboardingStep.screen.canSkip)
    }

    func testPermissionsFollowTheSwitches() {
        var choices = ScreenStepChoices()
        XCTAssertEqual(choices.permissions, [])
        choices.remember = true
        XCTAssertEqual(choices.permissions, [.accessibility])
        choices.readImages = true
        XCTAssertEqual(choices.permissions, [.accessibility, .screenRecording])
        choices.remember = false
        XCTAssertEqual(choices.permissions, [], "image reading alone asks for nothing")
    }

    func testWalkShowsOnePermissionAtATime() {
        var walk = ScreenPermissionWalk([.accessibility, .screenRecording])
        walk.refresh { _ in false }
        XCTAssertEqual(walk.current, .accessibility)
        walk.refresh { $0 == .accessibility }
        XCTAssertEqual(walk.current, .screenRecording)
        XCTAssertFalse(walk.isComplete)
        walk.refresh { _ in true }
        XCTAssertTrue(walk.isComplete)
        walk.refresh { $0 == .screenRecording }
        XCTAssertEqual(walk.current, .accessibility, "a revoked permission is waiting again")
    }

    func testSummaryAndExclusions() {
        var choices = ScreenStepChoices()
        XCTAssertEqual(choices.summary, "Off")
        choices.remember = true
        choices.retentionDays = 7
        XCTAssertEqual(choices.summary, "On · kept 7 days")
        choices.exclude(" com.apple.Notes ")
        choices.exclude("com.apple.Notes")
        choices.exclude("  ")
        XCTAssertEqual(choices.excludedApps, ["com.apple.Notes"])
    }

    func testSettingsPagesOpenTheRightPrivacyPane() {
        XCTAssertTrue(ScreenPermission.accessibility.settingsURL.hasSuffix("Privacy_Accessibility"))
        XCTAssertTrue(ScreenPermission.screenRecording.settingsURL.hasSuffix("Privacy_ScreenCapture"))
    }
}
