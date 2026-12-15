import IronPetKit
import XCTest

/// Phase 3 against the mock server: the five tabs, a streamed reply and an approval.
final class PhaseThreeUITests: XCTestCase {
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

    private func pair() {
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
    }

    private func openChat() {
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    // S18
    func testTheTabBarHasFiveTabsAndDeviceSitsBehindTheGear() {
        pair()
        XCTAssertTrue(app.tabBars.buttons["Pet"].appears(timeout: 20))
        let names = app.tabBars.buttons.allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(names, ["Pet", "Chat", "Inbox", "Agents", "More"])
        XCTAssertFalse(app.tabBars.buttons["Device"].exists)
        app.buttons["device-button"].tap()
        XCTAssertTrue(app.buttons["unpair-button"].appears(timeout: 10), "the Device screen opens from the gear")
        attach("device")
    }

    // S15
    func testAllowSendsTheDecisionAndTheCardGoesWhenTheMacSaysSo() {
        server.chat.approvals = [RemoteApproval(id: "ap-1", title: "Run this command?", detail: "npm test")]
        pair()
        openChat()
        let allow = app.buttons["allow-ap-1"]
        XCTAssertTrue(allow.appears(timeout: 20))
        attach("approval")
        allow.tap()
        let decided = NSPredicate { _, _ in self.server.requests.contains { $0.path == "/v1/chat/approvals/ap-1" && $0.json["allow"] as? Bool == true } }
        wait(for: [XCTNSPredicateExpectation(predicate: decided, object: nil)], timeout: 10)
        XCTAssertTrue(any("approval-ap-1").vanishes(timeout: 10), "the card goes after chat.state approvals")
    }

    func testSendingAMessageShowsItInTheTranscript() {
        pair()
        openChat()
        let input = app.textViews["chat-input"]
        XCTAssertTrue(input.appears(timeout: 20))
        input.tap()
        input.typeText("hello")
        app.buttons["send-button"].tap()
        let sent = NSPredicate { _, _ in self.server.requests.contains { $0.path == "/v1/chat/current/messages" && $0.json["text"] as? String == "hello" } }
        wait(for: [XCTNSPredicateExpectation(predicate: sent, object: nil)], timeout: 10)
        XCTAssertTrue(app.staticTexts["hello"].appears(timeout: 10))
    }
}
