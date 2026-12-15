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

    /// The phone's Automations screen lists the synced automations read-only. Pausing and asking the Mac for a new one are offline actions of #938.
    func testAutomationsOpenOnThePhonesCopyAndAskTheMacNothing() {
        pairAndOpenMore("more-automations")
        XCTAssertTrue(any("local-automations").appears(timeout: 10), "the screen reads the phone's copy")
        XCTAssertFalse(app.buttons["new-automation-menu"].exists, "a new automation is asked of the Mac in #938")
        XCTAssertEqual(server.count("POST /v1/automations/request"), 0)
    }

    /// The phone's Meetings are its own: the list, the recorder and the transcript run on the phone, and Settings only turns meetings off.
    func testMeetingsOpenOnThePhone() {
        pairAndOpenMore("more-meetings")
        XCTAssertTrue(any("standalone-meetings").appears(timeout: 10), "the phone's Meetings screen opens")
        XCTAssertTrue(any("standalone-record").exists, "the phone records its own meetings")
        XCTAssertFalse(any("unlock-meetings").exists, "the text is on the phone, with no Mac to unlock it")
        attach("meetings")
    }
}
