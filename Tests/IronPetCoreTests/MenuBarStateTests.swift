import XCTest
@testable import IronPetCore

final class MenuBarStateTests: XCTestCase {
    func testIdleStateHasNoBadgeAndIdleLabel() {
        let state = MenuBarState.make(petName: "Ghost", mood: .idle, badge: 0)
        XCTAssertEqual(state.activity, .idle)
        XCTAssertEqual(state.attentionCount, 0)
        XCTAssertEqual(state.badgeText, "")
        XCTAssertFalse(state.activity.showsIndicator)
        XCTAssertEqual(state.accessibilityLabel, "Ghost — Idle")
    }

    func testRecordingWinsOverMoodAndDesktopHelper() {
        let state = MenuBarState.make(
            petName: "Ghost",
            mood: .needsInput,
            badge: 2,
            inboxCount: 1,
            desktopActive: true,
            meetingRecording: true
        )
        XCTAssertEqual(state.activity, .recording)
        XCTAssertEqual(state.attentionCount, 3)
        XCTAssertEqual(state.badgeText, "3")
        XCTAssertTrue(state.activity.showsIndicator)
        XCTAssertEqual(state.accessibilityLabel, "Ghost — Recording meeting, 3 items need attention")
    }

    func testNeedsInputAndFailedMapToNeedsAttention() {
        let waiting = MenuBarState.make(petName: "Ghost", mood: .needsInput, badge: 1)
        XCTAssertEqual(waiting.activity, .needsAttention)
        XCTAssertEqual(waiting.accessibilityLabel, "Ghost — 1 item needs attention")

        let failed = MenuBarState.make(petName: "Ghost", mood: .failed, badge: 0)
        XCTAssertEqual(failed.activity, .needsAttention)
        XCTAssertEqual(failed.accessibilityLabel, "Ghost — Needs attention")
    }

    func testListeningAttentiveAndDesktopWorkingStates() {
        let listening = MenuBarState.make(petName: "Ghost", mood: .listening, badge: 0)
        XCTAssertEqual(listening.activity, .listening)
        XCTAssertEqual(listening.accessibilityLabel, "Ghost — Listening")

        let attentive = MenuBarState.make(petName: "Ghost", mood: .attentive, badge: 0)
        XCTAssertEqual(attentive.activity, .listening)
        XCTAssertEqual(attentive.accessibilityLabel, "Ghost — Listening")

        let desktopWorking = MenuBarState.make(petName: "Ghost", mood: .idle, badge: 0, desktopActive: true)
        XCTAssertEqual(desktopWorking.activity, .working)
        XCTAssertEqual(desktopWorking.accessibilityLabel, "Ghost — Working")

        let workingSessions = MenuBarState.make(petName: "Ghost", mood: .working, badge: 2)
        XCTAssertEqual(workingSessions.activity, .working)
        XCTAssertEqual(workingSessions.attentionCount, 0)
        XCTAssertEqual(workingSessions.badgeText, "")
        XCTAssertEqual(workingSessions.accessibilityLabel, "Ghost — Working")
    }

    func testInboxCountPromotesIdleToNeedsAttentionAndCapsAt99Plus() {
        let inbox = MenuBarState.make(petName: "Ghost", mood: .idle, badge: 0, inboxCount: 4)
        XCTAssertEqual(inbox.activity, .needsAttention)
        XCTAssertEqual(inbox.badgeText, "4")

        let huge = MenuBarState.make(petName: "", mood: .needsInput, badge: 60, inboxCount: 55)
        XCTAssertEqual(huge.badgeText, "99+")
        XCTAssertEqual(huge.accessibilityLabel, "IronPet — 115 items need attention")
    }
}
