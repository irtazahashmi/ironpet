import IronPetKit
import XCTest

/// No chat state changes the height or position of anything in the transcript. A failed message shows its state on its bubble, and the
/// network strip shows once. The look of a sending message, the working row and the long-press menu are covered by OutgoingLookTests and
/// TypingDotsTests.
class ChatSendStatesUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    /// The chat the steps run on. A subclass sets `.phone`, whose agent and chat server the launch arguments script.
    var surface: ChatSurface { .mac }

    /// How a send behaves: the first `failSends` sends fail, and the others are answered at once.
    private func launch(dark: Bool = false, failSends: Int = 0) {
        if surface == .phone {
            let extra = ["--preview-phone-reply", "Done.", "--preview-phone-send-delay", "0", "--preview-phone-fail-sends", "\(failSends)"]
            app.launchPhoneSession(items: server.chat.items, extra: extra + (dark ? ["--force-dark"] : []))
            return
        }
        if failSends > 0 { server.brokenRoutes = ["/v1/chat/current/messages": 500] }
        app.launchArguments = ["--reset-credentials", "--network-strip-delay", "3", "--network-retry-ms", "100"] + (dark ? ["--force-dark"] : [])
        app.launch()
        let field = app.textFields["pairing-link-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.tap()
        field.typeText(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        // Right after pairing the tab bar can still be animating in: the tap then lands at (-1, -1) and does nothing. Tap when the
        // button is hittable, and once more if the chat did not open.
        XCTAssertTrue(tab.becomesHittable(timeout: 10), "the Chat tab is hittable")
        tab.tap()
        let input = app.textViews["chat-input"]
        if !input.appears(timeout: 5) { tab.tap() }
        XCTAssertTrue(input.appears(timeout: 20), "the chat opens")
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func attach(_ name: String, dark: Bool) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "\(name)-\(dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func send(_ text: String) {
        let input = app.textViews["chat-input"]
        input.tap()
        input.typeText(text)
        app.buttons["send-button"].tap()
    }

    /// The frame of the one bubble that holds `text`.
    private func bubble(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-' AND label CONTAINS %@", text)).firstMatch
    }

    /// Light, then dark on a relaunch.
    private func inLightAndDark(_ steps: (Bool) throws -> Void) throws {
        for dark in [false, true] {
            if dark {
                // A fresh mock Mac, so the first pass leaves no message or running turn behind.
                app.terminate()
                app = XCUIApplication()
                server.stop()
                server = MockIronPetServer()
                try server.start()
            }
            try steps(dark)
        }
    }

    // S2. The dimmed "Sending" look and the VoiceOver state are covered by OutgoingLookTests.
    func testAFailedMessageHasARetryButtonBesideItAndNoRowBelow() throws {
        try inLightAndDark { dark in
            launch(dark: dark, failSends: 1)
            send("will fail")
            let retry = app.buttons["outgoing-retry"]
            XCTAssertTrue(retry.appears(timeout: 20))
            XCTAssertEqual(retry.label, "Retry sending")
            XCTAssertGreaterThanOrEqual(retry.frame.width, 44)
            XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
            let failed = bubble("will fail")
            XCTAssertTrue((failed.value as? String ?? "").hasPrefix("Not sent"), "VoiceOver reads the failure")
            XCTAssertFalse(any("outgoing-failed").exists, "no row below the bubble")
            XCTAssertLessThanOrEqual(retry.frame.maxX, failed.frame.minX + 8, "the button sits beside the bubble, clear of the source label and the time under it")
            attach("message-failed", dark: dark)
            let before = failed.frame
            if surface == .mac { server.brokenRoutes = [:] }
            retry.tap()
            XCTAssertTrue(retry.vanishes(timeout: 20))
            XCTAssertFalse(app.staticTexts["Delivered"].exists, "no Delivered mark")
            XCTAssertEqual(bubble("will fail").frame.height, before.height, accuracy: 0.5, "the bubble keeps its height when it recovers")
            XCTAssertFalse((bubble("will fail").value as? String ?? "").hasPrefix("Not sent"), "the failure is gone")
        }
    }

    // S8
    func testAnUnreachableMacShowsOneStripAndNoErrorRowInChat() throws {
        // Needs the Mac: it stops the mock Mac and reads the network strip. A phone session has no Mac to lose.
        if surface == .phone { throw XCTSkip("the unreachable-Mac strip needs a Mac") }
        try inLightAndDark { dark in
            launch(dark: dark)
            server.stop()
            send("typed while away")
            XCTAssertTrue(any("network-strip").appears(timeout: 20))
            XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "network-strip").count, 1)
            XCTAssertFalse(any("chat-error").exists)
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH \"Can't reach your Mac\" AND label CONTAINS \"Retrying\"")).firstMatch.exists)
            attach("chat-one-strip", dark: dark)
            // The outbox survives a relaunch and the next test's server would receive this message and start a turn. Delete it.
            // A first send that has not failed yet cannot be deleted, so the menu has no Delete until the message waits for the Mac.
            // The strip can show before that, so wait for the bubble to say it waits before opening the menu.
            XCTAssertTrue(pollUntil(timeout: 30) { (self.bubble("typed while away").value as? String) == "Waiting to send" }, "the message waits for the Mac")
            // The strip and the bubble's state change relayout the chat, and a press that lands during it opens no menu. Press again, at most three times.
            var attempts = 0
            repeat {
                bubble("typed while away").press(forDuration: 1.2)
                attempts += 1
            } while !app.buttons["outgoing-delete"].appears(timeout: 8) && attempts < 3
            XCTAssertTrue(app.buttons["outgoing-delete"].exists, "the menu offers Delete for a waiting message")
            app.buttons["outgoing-delete"].tap()
            XCTAssertTrue(bubble("typed while away").vanishes(timeout: 10), "the waiting message is deleted")
        }
    }
}
