import IronPetKit
import XCTest

/// A network state has one place on screen and does not move the content. The strip follows the phone's syncs with its Macs and the live reads of the paired Mac. The mock Mac runs in the test runner, so the test stops and
/// restarts it to drop and restore the connection. `--network-strip-delay` shortens the 10 s wait and `--network-retry-ms` the retry wait.
/// When the strip shows (`NetworkHealthTests`), the full-page error and its retry (`LoadErrorTests`), the waiting clock and the failed
/// mark (`OutgoingLookTests`) and the reads after the Mac returns (`NetworkHealthTests`) are unit tests.
final class NetworkStatesUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func launch() {
        app.launchArguments = ["--reset-credentials", "--auto-unlock", "--network-strip-delay", "3", "--network-retry-ms", "100"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        XCTAssertTrue(app.tabBars.buttons["Agents"].appears(timeout: 20))
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func openTab(_ name: String) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.appears(timeout: 10))
        tab.tap()
    }

    /// The error rows the screens used to show. None of them exists any more.
    private var errorRows: [String] { ["agents-error", "inbox-error", "alerts-error", "automations-error", "meetings-error", "screen-error", "settings-error", "pet-error", "chat-error"] }

    // S1, S2
    func testTheStripShowsOnEveryTabAfterTheDelayAndNothingMoves() {
        launch()
        openTab("Agents")
        let row = app.buttons["agent-s-needs"]
        XCTAssertTrue(row.appears(timeout: 20), "the agent list loaded")
        let before = row.frame

        server.stop()
        // The strip is the phone's, and a failed live read of the Mac starts its 3 s count. Whether it stays away before then is `NetworkHealthTests`.
        XCTAssertTrue(any("network-strip").appears(timeout: 20), "the strip shows after the delay")
        XCTAssertTrue(app.staticTexts["Can't reach your Mac"].appears(timeout: 5))
        XCTAssertEqual(row.frame, before, "the list did not move when the strip showed")
        for id in errorRows { XCTAssertFalse(any(id).exists, "\(id) is gone") }
        XCTAssertFalse(app.staticTexts["The request timed out."].exists)
        XCTAssertFalse(any("load-error").exists, "a screen that loaded keeps its data")

        let stripFrame = any("network-strip").frame
        for tab in ["Pet", "Chat", "Inbox", "More"] {
            openTab(tab)
            XCTAssertTrue(any("network-strip").appears(timeout: 5), "the strip shows on \(tab)")
            XCTAssertEqual(any("network-strip").frame, stripFrame, "the strip sits in the same place and has the same height on \(tab)")
        }

        try? server.start()
        openTab("Agents")
        // The strip hides on the next event socket reconnect, which the 100 ms retry wait keeps close.
        XCTAssertTrue(any("network-strip").vanishes(timeout: 30), "the strip hides when the Mac is back")
        XCTAssertEqual(row.frame, before, "the list did not move when the strip hid")
    }
}
