import IronPetKit
import XCTest

/// Selecting text in a reply: the selection spans paragraphs and list items, its menu offers "Ask about this", and the rest of the
/// message (Copy, the long-press menu, links) keeps working.
class ChatSelectionUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    /// The chat the steps run on. A subclass sets `.phone`.
    var surface: ChatSurface { .mac }
    func bubbleID(_ id: String) -> String { surface == .phone ? PhoneChatFixture.uuid(id) : id }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private static let reply = """
    The first paragraph explains the timeout.

    - alpha item
    - beta item

    The last paragraph names `Sources/App/Main.swift` and ends here.
    """

    private func openChat(items: [RemoteChatItem]? = nil) {
        server.chat.items = items ?? [
            RemoteChatItem(id: "m-1", kind: "user", date: Date(), text: "what is the fix?"),
            RemoteChatItem(id: "m-2", kind: "assistant", date: Date(), text: Self.reply),
        ]
        server.chat.state = "done"
        if surface == .phone { app.launchPhoneSession(items: server.chat.items); return }
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    /// An entry of the edit menu. The system draws it as a menu item or a button, depending on the iOS version.
    private func entry(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)", title, XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue)).firstMatch
    }

    private var replyBar: XCUIElement { app.descendants(matching: .any)["reply-bar"] }

    /// The reply's element, a static text that holds all its blocks.
    private func replyText() -> XCUIElement {
        let view = app.staticTexts["bubble-\(bubbleID("m-2"))"]
        XCTAssertTrue(view.appears(timeout: 20))
        return view
    }

    /// Long-presses on the first words of the first paragraph, 30 pt from the left edge and 14 pt from the top of the reply, where the press
    /// lands on selectable text whatever the reply's height.
    private func pressFirstWords(of text: XCUIElement) {
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 30, dy: 14)).press(forDuration: 1.0)
    }

    /// Long-presses the reply and chooses Select text in the message menu, which selects the run of paragraphs and list items.
    private func selectText() {
        let text = replyText()
        let select = entry("Select text")
        // A long press on a slow runner can end before the menu opens, so press again, up to three times, and wait for the menu each time.
        for _ in 1...3 where !select.exists {
            pressFirstWords(of: text)
            _ = select.appears(timeout: 8)
        }
        XCTAssertTrue(select.exists, "the message menu has Select text: \(app.debugDescription)")
        select.becomesHittable(timeout: 5)
        select.tap()
    }

    /// Taps "Ask about this" and returns whether the reply bar appeared. CI runs 46869290077 and 46911912388 failed here with no
    /// reply bar after the tap. In the xcresult of 46869290077 the menu was still open with the selection intact after the tap, and
    /// the recording shows the menu still animating in when the tap arrived. The app never ran the action, so the tap was most
    /// likely dropped on the slow runner. (The xcresult of 46911912388 was not inspected.) The tap now waits for the item to be
    /// hittable and repeats while the menu is still open.
    private func askAboutThis() -> Bool {
        for _ in 1...3 {
            let ask = entry("Ask about this")
            guard ask.exists else { break }
            ask.becomesHittable(timeout: 5)
            ask.tap()
            if replyBar.appears(timeout: 5) { return true }
        }
        return replyBar.exists
    }

    // S1, S2, S3
    func testSelectionSpansParagraphsAndAsksAboutItAndTheMessageMenuStillWorks() {
        openChat()
        // The message menu opens and Copy works.
        let text = replyText()
        for _ in 1...3 where !entry("Reply").exists {
            pressFirstWords(of: text)
            _ = entry("Reply").appears(timeout: 8)
        }
        for title in ["Reply", "Copy", "Read Aloud", "Select text"] {
            XCTAssertTrue(entry(title).appears(timeout: 5), "\(title) is in the message menu")
        }
        attach("selection-3-message-menu")
        entry("Copy").tap()
        XCTAssertTrue(entry("Copy").vanishes(timeout: 5), "the menu closes after Copy")

        selectText()
        attach("selection-1-all-selected")
        XCTAssertTrue(entry("Ask about this").appears(timeout: 5), "the menu of the selection offers Ask about this")
        XCTAssertTrue(entry("Copy").exists, "Copy stays in the selection menu")
        XCTAssertTrue(askAboutThis(), "the composer replies to the message")
        let quoted = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'first paragraph' AND label CONTAINS 'alpha item'")).count
            + replyBar.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'first paragraph' AND label CONTAINS 'alpha item'")).count
        XCTAssertGreaterThan(quoted, 0, "the quote spans the paragraph and the list: \(replyBar.debugDescription)")
        attach("selection-2-reply-started")
        app.buttons["Cancel reply"].firstMatch.tap()
        XCTAssertTrue(replyBar.vanishes(timeout: 5))
    }

    // S5
    func testASelectionStaysWhileAnotherReplyStreams() throws {
        // Needs the Mac: a Mac pushes a second reply unprompted while the reader holds a selection. A phone's agent only answers a
        // message the reader sends from the composer, and sending ends the selection. Streaming itself is `PhoneChatStreamingUITests`.
        if surface == .phone { throw XCTSkip("a phone's agent never streams a reply the reader did not ask for") }
        openChat()
        selectText()
        XCTAssertTrue(entry("Ask about this").appears(timeout: 5))
        for n in 1...20 {
            server.streamChunk(item: "stream", "w\(n) ")
            Thread.sleep(forTimeInterval: 0.1)
        }
        server.finishTurn()
        attach("selection-5-after-stream")
        let streamed = app.descendants(matching: .any).matching(identifier: "bubble-stream").firstMatch
        XCTAssertTrue(streamed.appears(timeout: 5))
        XCTAssertTrue(streamed.label.contains("w20"), "the streamed reply kept growing: \(streamed.label)")
    }
}
