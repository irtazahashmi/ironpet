import IronPetKit
import XCTest

/// A form with several questions shows one question at a time, with Back, Next and a page label. The card keeps its height from page to page.
final class ChatFormPagesUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func question(_ n: Int, required: Bool = true) -> [RemoteFormField] {
        [RemoteFormField(id: "question_\(n)", title: "Which pasta shape for dish \(n + 1)?", detail: n == 1 ? "Pick the one the guests asked for, and say why if none fits." : "", required: required, type: "single",
                         options: [RemoteFormOption(value: "penne", title: "Penne"), RemoteFormOption(value: "fusilli", title: "Fusilli")]),
         RemoteFormField(id: "question_\(n)_custom", title: "Other", type: "text")]
    }

    private func openChat(questions: Int, extraArguments: [String] = []) {
        server.chat.items = [RemoteChatItem(id: "m-1", kind: "user", date: Date(), text: "plan the dinner")]
        server.chat.state = "running"
        server.chat.forms = [RemoteForm(id: "form-1", message: "A few dinner questions", fields: (0..<questions).flatMap { question($0) })]
        app.launchArguments = ["--reset-credentials"] + extraArguments
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    private var label: XCUIElement { app.staticTexts["page-form-1"] }
    private var back: XCUIElement { app.buttons["back-form-1"] }
    private var next: XCUIElement { app.buttons["next-form-1"] }
    private var submit: XCUIElement { app.buttons["submit-form-1"] }

    func testThreeQuestionsPageWithBackAndNext() {
        openChat(questions: 3)
        XCTAssertTrue(label.appears(timeout: 10))
        XCTAssertEqual(label.label, "1 of 3")
        XCTAssertTrue(app.buttons["option-question_0-penne"].exists)
        XCTAssertFalse(app.buttons["option-question_1-penne"].exists, "only the first question shows")
        XCTAssertFalse(back.isEnabled)
        XCTAssertTrue(next.isEnabled)
        XCTAssertFalse(submit.exists, "Submit waits for the last page")
        attach("page-1")
        let composer = app.textViews["chat-input"]
        let composerBefore = composer.frame
        let header = app.staticTexts["A few dinner questions"]
        let headerBefore = header.frame

        app.buttons["option-question_0-fusilli"].tap()
        next.tap()
        XCTAssertEqual(label.label, "2 of 3")
        XCTAssertTrue(app.buttons["option-question_1-penne"].appears(timeout: 5))
        XCTAssertFalse(app.buttons["option-question_0-penne"].exists)
        XCTAssertTrue(back.isEnabled)
        XCTAssertEqual(composer.frame, composerBefore, "the composer stays where it was")
        XCTAssertEqual(header.frame, headerBefore, "the card header stays where it was")

        back.tap()
        XCTAssertEqual(label.label, "1 of 3")
        let kept = app.buttons["option-question_0-fusilli"]
        XCTAssertTrue(kept.appears(timeout: 5))
        XCTAssertEqual(server.chat.forms.first?.answers["question_0"], .text("fusilli"), "the first answer is still held after going back")

        next.tap(); next.tap()
        XCTAssertEqual(label.label, "3 of 3")
        XCTAssertFalse(next.exists)
        XCTAssertTrue(submit.exists)
        XCTAssertEqual(composer.frame, composerBefore, "the composer stays put on the last page too")
        XCTAssertEqual(header.frame, headerBefore, "the card header stays put on the last page too")
        attach("page-3")
    }

    /// On the last page the Submit button holds one line of text, so it is not taller than one line of Back and the row does not grow.
    /// A wrapped label is two lines or more, which is at least twice the height of Back. At the largest accessibility text size the
    /// controls stack, and Submit still holds a single line.
    func testSubmitOnTheLastPageIsOneLineAtTheDefaultAndTheLargestTextSize() {
        for largest in [false, true] {
            if largest { app.terminate(); app = XCUIApplication() }
            openChat(questions: 2, extraArguments: largest ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
            XCTAssertTrue(next.appears(timeout: 10))
            next.tap()
            XCTAssertTrue(label.labelContains("2 of 2", timeout: 5))
            XCTAssertTrue(submit.appears(timeout: 5))
            XCTAssertLessThan(submit.frame.height, 1.5 * back.frame.height, "Submit is a single line, as tall as Back and not two lines")
            if largest { XCTAssertGreaterThan(submit.frame.minY, back.frame.maxY - 1, "the controls stack, with Submit below Back") }
            attach(largest ? "submit-largest-text" : "submit-last-page")
        }
    }
}
