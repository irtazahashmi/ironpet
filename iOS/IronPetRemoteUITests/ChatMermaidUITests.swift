import IronPetKit
import XCTest

/// Mermaid diagrams in the chat: a valid one draws as a diagram in light and dark. An invalid one shows its source, which MermaidTests
/// covers. Screenshots go to the test attachments.
class ChatMermaidUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!
    var dark = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }


    static let valid = "Here is the flow:\n\n```mermaid\ngraph TD\n  A[Login] --> B[Refresh token]\n  B --> C{Expired?}\n  C -->|yes| A\n  C -->|no| D[Done]\n```\n\nThat is all."
    static let invalid = "Broken:\n\n```mermaid\nthis is not ((a diagram\n```"

    private func fixture(_ items: [RemoteChatItem]) {
        server.chat.items = items
        server.chat.state = "done"
    }

    private func reply(_ id: String, _ text: String) -> RemoteChatItem { RemoteChatItem(id: id, kind: "assistant", date: Date(), text: text) }

    private func openChat() {
        app.launchArguments = ["--reset-credentials"] + (dark ? ["--force-dark"] : [])
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private var diagram: XCUIElement { app.descendants(matching: .any)["mermaid-block"].firstMatch }
    private var codeBlock: XCUIElement { app.descendants(matching: .any)["code-block"].firstMatch }

    // S1. Light, then dark on a relaunch. The unit tests in MermaidTests cover the invalid source, the natural height and scrolling back.
    func testAValidDiagramDrawsInLightAndInDark() {
        for isDark in [false, true] {
            if isDark { app.terminate(); app = XCUIApplication() }
            dark = isDark
            fixture([reply("m1", Self.valid)])
            openChat()
            XCTAssertTrue(diagram.appears(timeout: 30), "the diagram shows")
            XCTAssertFalse(codeBlock.exists, "the source is not drawn next to it")
            XCTAssertLessThanOrEqual(diagram.frame.maxX, app.frame.width, "a diagram that fits the screen does not run past it")
            attach("mermaid-\(dark ? "dark" : "light")")
        }
    }
}
