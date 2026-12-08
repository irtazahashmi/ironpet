import IronPetKit
import XCTest

/// #710: a phone session is the same chat screen as a computer's session. These run the steps of the Mac-session chat tests (open, type,
/// send, read the reply, open the menu, scroll) against a phone session, whose agent answers with a scripted reply
/// (`--preview-phone-reply`). Steps that need a Mac are left out.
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

    private func send(_ app: XCUIApplication, _ text: String) {
        let input = app.textViews["chat-input"]
        XCTAssertTrue(input.appears(timeout: 20), "a phone session shows the shared composer")
        input.tap()
        input.typeText(text)
        element(app, "send-button").tap()
    }

    /// S1 and S3: the phone session has the shared screen's parts, and its reply renders as markdown with the link as a link.
    func testAPhoneSessionHasTheSharedLayoutAndRendersMarkdown() {
        let app = launch()
        send(app, "How does the refresh work?")
        XCTAssertTrue(app.staticTexts["How does the refresh work?"].appears(timeout: 10), "the user's bubble")
        let reply = replyText(app)
        XCTAssertTrue(reply.appears(timeout: 20), "the agent's reply shows")
        XCTAssertFalse(reply.label.contains("**"), "bold renders, it is not raw markdown: \(reply.label)")
        XCTAssertFalse(reply.label.contains("]("), "the link renders, it is not raw markdown: \(reply.label)")
        XCTAssertEqual(reply.label, "See the docs and refresh early.")
        XCTAssertTrue(element(app, "speak-button").exists, "the speaker button on each reply")
        XCTAssertTrue(element(app, "mic-button").exists, "the mic button beside the field")
        XCTAssertTrue(element(app, "transcript").exists)
        XCTAssertTrue(element(app, "chat-title").exists, "the pet's name in the header, as for a computer")
        XCTAssertTrue(element(app, "attach-button").exists, "the phone's agent reads photos, so the composer attaches them")
        element(app, "chat-more-button").tap()
        XCTAssertTrue(element(app, "chat-session-device").appears(timeout: 5), "the device label is the one visible difference")
        XCTAssertFalse(element(app, "chat-settings-button").exists, "the phone's agent has no chat options to change")
        screenshot(app, "phone-session")
    }

    /// S4: the attach menu of a phone session offers photos, and no File item, because the agent reads photos only.
    func testTheAttachMenuOffersPhotosOnly() {
        let app = launch()
        let attach = app.buttons["attach-button"]
        XCTAssertTrue(attach.appears(timeout: 20), "the attach button shows in a phone session")
        // A tap at the button's centre. A plain `tap()` scrolls to the element first, which fails on some simulators.
        attach.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["attach-photo"].appears(timeout: 5), "the menu offers Photo")
        XCTAssertFalse(app.buttons["File"].exists, "the agent cannot read other files")
        screenshot(app, "phone-session-attach-menu")
    }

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

    /// S4 (menu and Chats): the shared menu opens the phone's Chats list, and New chat there starts an empty phone session.
    func testTheSharedMenuOpensTheChatsListAndStartsANewChat() {
        let app = launch()
        send(app, "Hello")
        XCTAssertTrue(replyText(app).appears(timeout: 20))
        element(app, "chat-more-button").tap()
        element(app, "threads-button").tap()
        XCTAssertTrue(element(app, "standalone-history").appears(timeout: 5))
        element(app, "standalone-new-chat").tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 5))
        XCTAssertFalse(app.staticTexts["Hello"].exists, "the new chat is empty")
    }

    /// S1: tool calls fold into one summary row, as for a computer's session, and the user's bubble has the device and time line. The
    /// shared rule counts steps by their first word, and the phone's labels ("Reading memory") are not commands, so the row reads
    /// "Used 3 tools" where a Mac's `Ran ...` steps read "Ran N commands".
    func testToolCallsFoldIntoARanSummaryRow() {
        let app = XCUIApplication()
        let now = Date()
        app.launchPhoneSession(items: [
            RemoteChatItem(id: "u", kind: "user", date: now, text: "Check the build"),
            RemoteChatItem(id: "t1", kind: "tool", date: now, text: "Reading memory"),
            RemoteChatItem(id: "t2", kind: "tool", date: now, text: "Reading the inbox"),
            RemoteChatItem(id: "t3", kind: "tool", date: now, text: "Working"),
            RemoteChatItem(id: "a", kind: "assistant", date: now, text: "The build is green."),
        ])
        let summary = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Used 3 tools'")).firstMatch
        XCTAssertTrue(summary.appears(timeout: 20), "three tool lines fold into one row: \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts["Reading memory"].exists, "no row of its own for each tool call")
        XCTAssertTrue(app.staticTexts["iPhone"].exists, "the device label under the user's bubble")
        screenshot(app, "phone-session-folded")
    }
}
