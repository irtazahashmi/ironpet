import IronPetKit
import XCTest

/// No chat state changes the height or position of anything in the transcript. A message shows its state on its bubble, and the
/// working row has its final size from the first frame.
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

    /// How a send behaves: it answers after `sendDelay` seconds, and the first `failSends` sends fail.
    private func launch(dark: Bool = false, sendDelay: Int = 0, failSends: Int = 0, hold: Int = 0) {
        if surface == .phone {
            var extra = ["--preview-phone-reply", "Done.", "--preview-phone-send-delay", "\(sendDelay * 1000)", "--preview-phone-fail-sends", "\(failSends)"]
            if hold > 0 { extra += ["--preview-phone-hold", "\(hold * 1000)"] }
            app.launchPhoneSession(items: server.chat.items, extra: extra + (dark ? ["--force-dark"] : []))
            return
        }
        server.sendDelay = TimeInterval(sendDelay)
        if failSends > 0 { server.brokenRoutes = ["/v1/chat/current/messages": 500] }
        app.launchArguments = ["--reset-credentials", "--auto-unlock", "--network-strip-delay", "3", "--network-retry-ms", "100"] + (dark ? ["--force-dark"] : [])
        app.launch()
        let field = app.textFields["pairing-link-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.tap()
        field.typeText(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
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

    private func assertSame(_ a: CGRect, _ b: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.minY, b.minY, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: 0.5, message, file: file, line: line)
    }

    // S1
    func testASendingMessageIsDimmedWithNoTextAndKeepsItsFrameWhenConfirmed() {
        for dark in [false, true] {
            if dark { app.terminate(); app = XCUIApplication() }
            // Typing and tapping take several seconds on a slow runner, and the bubble must still read "Sending" when the test looks.
            launch(dark: dark, sendDelay: 15)
            send("sending state \(dark)")
            let sending = bubble("sending state \(dark)")
            XCTAssertTrue(sending.appears(timeout: 10))
            XCTAssertEqual(sending.value as? String, "Sending", "VoiceOver reads the state")
            XCTAssertFalse(app.staticTexts["Sending…"].exists, "no text row")
            let before = sending.frame
            attach("message-sending", dark: dark)
            // The Mac's copy replaces the pending bubble. Look it up again until it is there and no longer reads "Sending". A failed
            // snapshot counts as "not yet", since the element can vanish for a moment while the row is replaced.
            let rows = { self.app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-' OR identifier BEGINSWITH 'queued-'")).allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)|\($0.value ?? "nil")" } }
            let deadline = Date().addingTimeInterval(45)
            var settled = false
            while Date() < deadline, !settled {
                if let snapshot = try? bubble("sending state \(dark)").snapshot() { settled = (snapshot.value as? String ?? "") != "Sending" }
                if !settled { Thread.sleep(forTimeInterval: 0.3) }
            }
            XCTAssertTrue(settled, "the message is confirmed. Rows: \(rows())")
            // The mock starts a turn when it confirms, and the transcript follows the new working row, so only the height is stable here.
            XCTAssertEqual(before.height, bubble("sending state \(dark)").frame.height, accuracy: 0.5, "the bubble does not resize when it is confirmed")
            XCTAssertEqual(before.minX, bubble("sending state \(dark)").frame.minX, accuracy: 0.5)
            attach("message-confirmed", dark: dark)
            // The mock started a turn. End it, or the next message waits in the Mac's queue. A phone's own turn ends by itself.
            if surface == .mac { server.sendDelay = 0; server.finishTurn() }
            XCTAssertTrue(any("running-row").vanishes(timeout: 10))
        }
    }

    // S2
    func testAFailedMessageHasARetryButtonBesideItAndNoRowBelow() { failedMessage(dark: false) }
    func testAFailedMessageHasARetryButtonBesideItAndNoRowBelowInDark() { failedMessage(dark: true) }

    private func failedMessage(dark: Bool) {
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

    // S4
    func testTheWorkingRowKeepsItsSizeWhenTheElapsedTimeStarts() { workingRow(dark: false) }
    func testTheWorkingRowKeepsItsSizeWhenTheElapsedTimeStartsInDark() { workingRow(dark: true) }

    private func workingRow(dark: Bool) {
        // The last message is the reader's own, so no reply text is streaming and the working row shows.
        server.chat.items = (1...6).map { RemoteChatItem(id: "old-\($0)", kind: $0 % 2 == 0 ? "user" : "assistant", date: Date(), text: "Earlier message number \($0)") }
        // On a phone the turn is its own: a message is sent, and the agent holds its reply for a minute, so the working row stays.
        launch(dark: dark, hold: 60)
        XCTAssertTrue(bubble("Earlier message number 6").appears(timeout: 20))
        if surface == .phone { send("keep working") } else {
            server.chat.running = true
            server.chat.state = "running"
            server.chat.runStarted = nil
            server.publish(RemoteEvent.chatState)
        }
        let row = any("running-row")
        XCTAssertTrue(row.appears(timeout: 10))
        XCTAssertTrue(any("typing-dots").appears(timeout: 10), "three dots show while the pet works")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+s'")).firstMatch.exists, "no seconds counter")
        XCTAssertFalse(app.progressIndicators.firstMatch.exists, "no spinner")
        let above = bubble("Earlier message number 6").frame
        let before = row.frame
        attach("working-before-start", dark: dark)
        if surface == .mac {
            server.chat.runStarted = Date().addingTimeInterval(-5)
            server.publish(RemoteEvent.chatState)
        } else {
            // The phone's server stamps the turn start itself, a moment after the turn begins.
            Thread.sleep(forTimeInterval: 3)
        }
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+s'")).firstMatch.exists, "the turn start does not bring a counter")
        assertSame(before, row.frame, "the working row keeps its place and height")
        XCTAssertEqual(above, bubble("Earlier message number 6").frame, "the rows above do not move")
        attach("working-with-start", dark: dark)
    }

    // S7
    func testTheLongPressPreviewOfAMessageHasASolidRoundedBackground() {
        server.chat.items = [RemoteChatItem(id: "u-1", kind: "user", date: Date(), text: "A question with invented words"),
                             RemoteChatItem(id: "a-1", kind: "assistant", date: Date(), text: "An answer with **bold** invented words.")]
        for dark in [false, true] {
            if dark { app.terminate(); app = XCUIApplication() }
            launch(dark: dark)
            for (id, name) in [("u-1", "preview-user"), ("a-1", "preview-reply")] {
                let message = bubble(id == "u-1" ? "A question" : "An answer")
                XCTAssertTrue(message.appears(timeout: 20))
                message.press(forDuration: 1.2)
                XCTAssertTrue(app.buttons["Copy"].appears(timeout: 5), "the menu keeps its items")
                if id == "a-1" { XCTAssertTrue(app.buttons["Select text"].exists, "Select text stays on a reply") }
                attach(name, dark: dark)
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
                XCTAssertTrue(app.buttons["Copy"].vanishes(timeout: 5))
            }
        }
    }

    // S8
    func testAnUnreachableMacShowsOneStripAndNoErrorRowInChat() throws { try oneStrip(dark: false) }
    func testAnUnreachableMacShowsOneStripAndNoErrorRowInChatInDark() throws { try oneStrip(dark: true) }

    private func oneStrip(dark: Bool) throws {
        // Needs the Mac: it stops the mock Mac and reads the network strip. A phone session has no Mac to lose.
        if surface == .phone { throw XCTSkip("the unreachable-Mac strip needs a Mac") }
        launch(dark: dark)
        server.stop()
        send("typed while away")
        XCTAssertTrue(any("network-strip").appears(timeout: 20))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "network-strip").count, 1)
        XCTAssertFalse(any("chat-error").exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH \"Can't reach your Mac\" AND label CONTAINS \"Retrying\"")).firstMatch.exists)
        attach("chat-one-strip", dark: dark)
        // The outbox survives a relaunch and the next test's server would receive this message and start a turn. Delete it.
        bubble("typed while away").press(forDuration: 1.2)
        if app.buttons["outgoing-delete"].appears(timeout: 5) { app.buttons["outgoing-delete"].tap() }
        XCTAssertTrue(bubble("typed while away").vanishes(timeout: 10), "the waiting message is deleted")
    }

    // S7
    func testTheLongPressPreviewOfAFailedMessageIsRedLikeItsBubble() {
        launch(failSends: 1)
        send("preview of a failure")
        XCTAssertTrue(app.buttons["outgoing-retry"].appears(timeout: 20))
        bubble("preview of a failure").press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Retry"].appears(timeout: 5), "the menu offers Retry")
        attach("preview-failed", dark: false)
    }
}
