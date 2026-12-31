import XCTest

/// The sheet after the first sync with a computer, in the simulator. That a fresh install shows the pairing screen only is a unit test
/// (`OneAppModeTests`).
final class StandaloneUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    /// Keeps a screenshot of the current screen with the test result.
    private func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// #796 S2: the sheet after a first sync lists what came from the computer and what was merged, in full, and Done closes it.
    func testTheSummaryOfTheFirstSyncShowsEveryRowAndClosesWithDone() {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-pairing-summary"]
        app.launch()
        XCTAssertTrue(element(app, "pairing-summary-sheet").appears(timeout: 20), "the sheet opens after the first sync")
        XCTAssertTrue(app.staticTexts["18 inbox items"].exists)
        XCTAssertTrue(app.staticTexts["the pet"].isHittable, "the merged rows are visible without scrolling")
        attachScreenshot(app, "pairing summary")
        app.buttons["pairing-summary-done"].tap()
        XCTAssertTrue(app.buttons["pairing-summary-done"].waitForNonExistence(timeout: 5), "Done closes it")
    }
}
