import IronPetKit
import XCTest

/// The long-press menu of a message, with the keyboard up and down. With the keyboard up the transcript used to scroll while the keyboard
/// hid, so the lifted message was drawn at its old place over another message and a bar showed under the tab bar.
class ChatMenuKeyboardUITests: XCTestCase {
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

    private func openChat() {
        var items: [RemoteChatItem] = []
        for n in 1...8 {
            items.append(RemoteChatItem(id: "u-\(n)", kind: "user", date: Date(), text: "question number \(n) about the build"))
            items.append(RemoteChatItem(id: "a-\(n)", kind: "assistant", date: Date(), text: "Answer number \(n): the build passes once the timeout is ten seconds."))
        }
        server.chat.items = items
        server.chat.state = "done"
        if surface == .phone { app.launchPhoneSession(items: server.chat.items); return }
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    /// Presses the bubble until the menu shows Reply, at most three times. A press can land while the chat lays out again and open no menu.
    /// A further press happens only when no Reply button showed within 5 s of the last one, so it never hits an open menu.
    private func openMenu(on bubble: XCUIElement) -> Bool {
        var attempts = 0
        repeat {
            bubble.press(forDuration: 1.2)
            attempts += 1
        } while !app.buttons["Reply"].appears(timeout: 5) && attempts < 3
        return app.buttons["Reply"].exists
    }

    func testTheMenuWithTheKeyboardUpAndDown() {
        openChat()
        let bubble = app.staticTexts["bubble-\(bubbleID("a-6"))"]
        XCTAssertTrue(bubble.appears(timeout: 20))
        attach("menu-1-keyboard-down-before")

        XCTAssertTrue(openMenu(on: bubble), "the menu opens with the keyboard down")
        attach("menu-2-keyboard-down-menu")
        // A tap outside the menu closes it. The selected tab's button is outside it and changes nothing else.
        app.tabBars.buttons["Chat"].tap()
        XCTAssertTrue(app.buttons["Reply"].vanishes(timeout: 5), "the menu closes")

        app.textViews["chat-input"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears(timeout: 10))
        let target = app.staticTexts["bubble-\(bubbleID("a-7"))"]
        XCTAssertTrue(target.appears(timeout: 5))
        attach("menu-3-keyboard-up-before")
        XCTAssertTrue(openMenu(on: target), "the menu opens with the keyboard up")
        attach("menu-4-keyboard-up-menu")
    }
}
