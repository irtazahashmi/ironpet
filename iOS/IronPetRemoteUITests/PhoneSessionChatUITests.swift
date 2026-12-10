import IronPetKit
import XCTest

/// #710: a phone session is the same chat screen as a computer's session. The picker is a system sheet, so this one step needs the running
/// app. The layout, the markdown, the attach menu, the Chats list and the folded tool row are unit tests in PhoneSessionChatTests and
/// ChatTranscriptTests.
final class PhoneSessionChatUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private static let reply = "See [the docs](https://example.com/auth) and **refresh early**."

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-mac-unreachable", "--preview-phone-reply", Self.reply]
        app.launch()
        return app
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The reply's text, whatever the number of accessibility elements the markdown renders into.
    private func replyText(_ app: XCUIApplication) -> XCUIElement { app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'refresh early'")).firstMatch }

    /// S1: a picked photo shows in the composer, then in the transcript above the message, and the reply comes back. Skips when the
    /// simulator's library is empty, as on a fresh CI runner; the unit tests cover the request the model receives.
    func testAPickedPhotoShowsInThePhoneTranscript() throws {
        let app = launch()
        let attach = app.buttons["attach-button"]
        XCTAssertTrue(attach.appears(timeout: 20))
        attach.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["attach-photo"].tap()
        let image = app.scrollViews.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        guard image.appears(timeout: 15) else { throw XCTSkip("the simulator's photo library is empty") }
        // The picker runs out of process, so wait for the cell to stop moving and tap its centre.
        var frame = image.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let next = image.frame
            if next == frame { break }
            frame = next
        }
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let thumbnail = element(app, "attachment-thumbnail-0")
        let end = Date().addingTimeInterval(20)
        while Date() < end, !thumbnail.exists {
            if let button = ["Add", "Done"].map({ app.buttons[$0] }).first(where: { $0.exists }) { button.tap(); break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(thumbnail.appears(timeout: 15), "the picked photo shows in the composer")
        let input = app.textViews["chat-input"]
        input.tap()
        input.typeText("What is in this photo?")
        element(app, "send-button").tap()
        XCTAssertTrue(element(app, "photo-photo-1.jpg").appears(timeout: 20), "the photo shows in the transcript as in a computer's session")
        XCTAssertTrue(replyText(app).appears(timeout: 20), "the agent answers")
        screenshot(app, "phone-session-photo")
    }
}
