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
        app.launchArguments = ["--reset-credentials"]
    }

    override func tearDown() { server.stop() }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func pairAndOpenMore(_ entry: String) {
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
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
        server.syncLog.addAutomation(id: "auto_1", name: "Morning brief")
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        XCTAssertTrue(pollUntil(timeout: 30) { self.server.count("POST /v1/sync/changes") > 0 }, "the first sync ran")
        // With the Mac away the screen shows the phone's copy. While it answers, the screen is the Mac's own list.
        sleep(2)
        server.stop()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.appears(timeout: 20))
        more.tap()
        XCTAssertTrue(app.buttons["more-automations"].appears(timeout: 10))
        app.buttons["more-automations"].tap()
        XCTAssertTrue(any("local-automations").appears(timeout: 30), "the screen reads the phone's copy")
        XCTAssertFalse(app.buttons["new-automation-menu"].exists, "a new automation is asked of the Mac in #938")
        XCTAssertEqual(server.count("POST /v1/automations/request"), 0)

        // #938 S3: with the Mac away, an action that cannot sync says it needs the Mac, on the phone's copy, and sends nothing.
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'local-automation-'")).firstMatch
        XCTAssertTrue(row.appears(timeout: 10), "a synced automation is listed")
        row.swipeLeft()
        let run = app.buttons["Run now"]
        XCTAssertTrue(run.appears(timeout: 5), "the swipe offers Run now")
        run.tap()
        XCTAssertTrue(any("local-automations-needs-mac").appears(timeout: 5), "the screen says it needs the Mac")
        XCTAssertTrue(row.exists, "nothing was removed or changed")
    }

    /// The phone's Meetings are its own: the list, the recorder and the transcript run on the phone, and Settings only turns meetings off.
    func testMeetingsOpenOnThePhone() {
        pairAndOpenMore("more-meetings")
        XCTAssertTrue(any("standalone-meetings").appears(timeout: 10), "the phone's Meetings screen opens")
        XCTAssertTrue(any("standalone-record").exists, "the phone records its own meetings")
        attach("meetings")
    }
}
