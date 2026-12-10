import IronPetKit
import XCTest

/// The Automations and Meetings screens behind the More tab, against the mock Mac. Which automations wait for approval and what Settings
/// patches are unit tests (`PhaseFourTests`).
final class PhaseFourUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
        app.launchArguments = ["--reset-credentials", "--auto-unlock"]
    }

    override func tearDown() { server.stop() }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func pairAndOpenMore(_ entry: String) {
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 20))
        more.tap()
        let row = app.buttons[entry]
        XCTAssertTrue(row.appears(timeout: 10))
        row.tap()
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testPausingAndTheNewAutomationRequestReachTheMac() {
        pairAndOpenMore("more-automations")
        let menu = app.buttons["new-automation-menu"]
        XCTAssertTrue(menu.appears(timeout: 10))
        // On the CI runner a plain tap() on this toolbar menu failed with "failed to scroll to visible" (kAXErrorCannotComplete),
        // and isHittable stayed false, although the button sat inside the screen. A tap at its centre does not scroll first.
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["new-automation-request"].tap()
        let field = app.textFields["automation-request-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.tap()
        field.typeText("tell me when CI breaks")
        app.buttons["automation-request-send"].tap()
        let sent = NSPredicate { _, _ in self.server.count("POST /v1/automations/request") == 1 }
        wait(for: [XCTNSPredicateExpectation(predicate: sent, object: nil)], timeout: 10)
        XCTAssertTrue(any("automations-notice").appears(timeout: 10))

        any("automation-water").tap()
        let pause = app.buttons["pause-resume"]
        XCTAssertTrue(pause.appears(timeout: 10))
        pause.tap()
        let paused = NSPredicate { _, _ in self.server.count("POST /v1/automations/water/pause") == 1 }
        wait(for: [XCTNSPredicateExpectation(predicate: paused, object: nil)], timeout: 10)
    }

    // S7
    func testMeetingsOpenAfterTheUnlockAndStopRecordingWorks() {
        server.meetingState = RemoteMeetingState(phase: "recording", appName: "Zoom")
        pairAndOpenMore("more-meetings")
        XCTAssertTrue(any("meeting-2026-11-14-1400").appears(timeout: 20), "the list shows once the unlock passed")
        XCTAssertTrue(any("recording-state").exists)
        XCTAssertFalse(app.buttons["Start recording"].exists)
        attach("meetings")
        any("meeting-2026-11-14-1400").tap()
        XCTAssertTrue(any("meeting-text").appears(timeout: 10))
        app.segmentedControls["meeting-kind"].buttons["Transcript"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'secret-word'")).firstMatch.appears(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["stop-recording"].tap()
        let stopped = NSPredicate { _, _ in self.server.count("POST /v1/meetings/stop") == 1 }
        wait(for: [XCTNSPredicateExpectation(predicate: stopped, object: nil)], timeout: 10)
        app.buttons["lock-meetings"].tap()
        XCTAssertTrue(app.buttons["unlock-meetings"].appears(timeout: 10), "locking shows the lock screen again")
        XCTAssertFalse(any("meeting-2026-11-14-1400").exists)

        // Settings only turns meetings off: the phone has no switch that turns them on.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let settings = app.buttons["more-settings"]
        scrollUntilHittable(settings, in: app)
        settings.tap()
        scrollUntilHittable(app.buttons["meetings-off"], in: app)
        XCTAssertFalse(app.switches["meetings-enabled"].exists, "the phone has no switch that turns meetings on")
    }
}
