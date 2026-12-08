import XCTest

/// Sync step 7c in the simulator, with the sample meetings of `--preview-sessions --preview-meetings`: a meeting whose audio arrived
/// plays, and one whose audio has not synced yet says which device has it (the offline notice of mockup 03).
final class MeetingAudioUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openMeetings(_ app: XCUIApplication) {
        app.launchArguments = ["--preview-sessions", "--preview-meetings"]
        app.launch()
    }

    func testAnArrivedAudioPlaysAndAMissingOneNamesTheDevice() {
        let app = XCUIApplication()
        openMeetings(app)
        XCTAssertTrue(app.staticTexts["Release planning"].appears(timeout: 10))
        app.staticTexts["Release planning"].tap()
        let play = app.buttons["meeting-audio-play"]
        XCTAssertTrue(play.appears(timeout: 10), "the audio that arrived has a player")
        XCTAssertTrue(app.staticTexts["0:00 / 1:35"].appears(timeout: 5), "the player knows the length")
        screenshot(app, "meeting-audio-player")
        play.tap()
        XCTAssertTrue(app.staticTexts["0:00 / 1:35"].vanishes(timeout: 5), "the position moves while it plays")
        screenshot(app, "meeting-audio-playing")
        play.tap()

        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Design review"].appears(timeout: 10))
        app.staticTexts["Design review"].tap()
        let notice = app.descendants(matching: .any)["meeting-audio-waiting"].firstMatch
        XCTAssertTrue(notice.appears(timeout: 10))
        XCTAssertTrue(notice.label.contains("has not synced yet from MacBook Pro"), notice.label)
        XCTAssertFalse(app.buttons["meeting-audio-play"].exists)
        XCTAssertTrue(app.staticTexts["meeting-summary"].exists, "the summary shows without the audio")
        screenshot(app, "meeting-audio-not-synced")
    }
}
