import IronPetKit
import XCTest

/// Phase 7: the chat looks and behaves like the Mac's. The fixture has one of every row the Mac draws, so the screenshots can sit
/// next to the Mac's `--render-previews` output (see `.am/evidence/PARITY.md`).
final class ChatParityUITests: XCTestCase {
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

    static let markdownReply = """
    ## Token refresh

    `login()` stores the session, then **refreshes the token** before it expires. See [the docs](https://example.com/auth).

    1. Read the expiry from the session
    2. Schedule `refreshToken()` 60 s early
       - retries twice on a network error
    3. Replace the stored token

    | Step | File |
    |------|------|
    | Login | `src/auth/login.ts` |
    | Refresh | `src/auth/session.ts` |

    ```ts
    await refreshToken(session)
    ```

    > The test was flaky because step 2 was not awaited.
    """

    static var longMessage: String { (1...60).map { "Line \($0) of a pasted log with enough words to be a real line" }.joined(separator: "\n") }

    private func tool(_ id: String, _ text: String, ok: Bool?) -> RemoteChatItem { RemoteChatItem(id: id, kind: "tool", date: Date(), text: text, ok: ok) }

    private func fixture() {
        let now = Date()
        server.chat.items = [
            RemoteChatItem(id: "f-user", kind: "user", date: now, text: "how does login refresh the token?"),
            tool("f-t1", "Ran `npm test -- login`", ok: false), tool("f-t2", "Read src/auth/session.ts", ok: true), tool("f-t3", "Edited src/auth/session.ts", ok: true),
            RemoteChatItem(id: "f-assistant", kind: "assistant", date: now, text: Self.markdownReply),
            RemoteChatItem(id: "f-notice", kind: "notice", date: now, text: "Automation ran at 10:00\nChecked 3 pull requests. **All green.**"),
            RemoteChatItem(id: "f-shot", kind: "screenshot", date: now, fileName: "shot.png", isImage: true),
            RemoteChatItem(id: "f-long", kind: "user", date: now, text: Self.longMessage),
            RemoteChatItem(id: "f-error", kind: "error", date: now, text: "The agent stopped: it could not reach the model."),
        ]
        server.chat.state = "done"
    }

    private func pair() {
        app.launchArguments = ["--reset-credentials"] + (dark ? ["--force-dark"] : [])
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
    }

    private func openChat() {
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private var jump: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'jump-to-latest' OR label == 'Jump to latest'")).firstMatch }

    private var transcript: XCUIElement { any("transcript").firstMatch }

    /// Scrolls the transcript towards older messages until `element` can be hit. The default chat text is one step bigger, so a row
    /// can end up behind the composer at the top of the transcript. Fails with the element's identifier after 12 swipes.
    private func scroll(to element: XCUIElement) {
        scrollUntilHittable(element, in: transcript, direction: .down)
        // The row can stop at the top edge, under the navigation bar, where a tap does not reach it. Drag the list down until the row is clear of the bar.
        let clearOfBar = app.navigationBars.firstMatch.frame.maxY + 60
        for _ in 0..<3 where element.frame.minY < clearOfBar {
            let window = app.windows.firstMatch
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)))
        }
    }

    /// Diagnostic for #972: opens and closes the notice 10 times. On the first miss it attaches the screen and hierarchy, taps once more
    /// and records whether the second tap opens it, then fails the test.
    private func repeatNoticeTaps(_ notice: XCUIElement, _ detail: XCUIElement) {
        func state() -> String { "frame \(notice.frame) exists \(notice.exists) hittable \(notice.isHittable) value \(String(describing: notice.value)) detail \(detail.exists)" }
        for round in 1...10 {
            let before = state()
            notice.tap()
            if !detail.appears(timeout: 5) {
                let after = state()
                notice.tap()
                let second = detail.appears(timeout: 5)
                let report = "round \(round)\nbefore: \(before)\nafter first tap: \(after)\nsecond tap opened it: \(second)\nnow: \(state())\n\n\(app.debugDescription)"
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "notice-miss-round-\(round)"
                shot.lifetime = .keepAlways
                add(shot)
                let tree = XCTAttachment(string: report)
                tree.name = "notice-miss-hierarchy-\(round)"
                tree.lifetime = .keepAlways
                add(tree)
                print("DIAG972 MISS \(report)")
                XCTFail("DIAG972 the first tap in round \(round) did not open the notice; the second tap opened it: \(second)")
                return
            }
            notice.tap()
            if !detail.vanishes(timeout: 5) { XCTFail("DIAG972 round \(round): the notice did not close"); return }
        }
        print("DIAG972 10 of 10 rounds opened and closed")
    }

    // S1, S4. Light, then dark on a relaunch.
    func testEveryRowTheMacDrawsInLightAndInDark() {
        for isDark in [false, true] {
            if isDark { app.terminate(); app = XCUIApplication() }
            dark = isDark
            everyRow()
        }
    }

    private func everyRow() {
        let name = dark ? "dark" : "light"
        fixture()
        pair()
        openChat()
        // The chat opens at its newest message: the error row, the long message and its "Show more".
        XCTAssertTrue(any("f-error").exists || app.staticTexts["The agent stopped: it could not reach the model."].appears(timeout: 20))
        attach("parity-bottom-\(name)")

        let toggle = any("collapse-toggle-f-long")
        XCTAssertTrue(toggle.appears(timeout: 10), "a long message collapses and offers Show more")
        XCTAssertTrue(toggle.label.hasPrefix("Show more"))
        let preview = any("bubble-f-long").label
        XCTAssertLessThan(preview.count, ChatMessageCollapse.maxCharacters, "the collapsed bubble holds only the start of the message")
        toggle.tap()
        XCTAssertTrue(app.buttons["Show less"].appears(timeout: 5), "a tap expands it")
        XCTAssertGreaterThan(any("bubble-f-long").label.count, ChatMessageCollapse.maxCharacters)
        attach("parity-long-expanded-\(name)")
        app.buttons["Show less"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show more'")).firstMatch.appears(timeout: 5))

        // The notice row: one muted line, and a tap shows the rest.
        let notice = any("notice-label").firstMatch
        let detail = any("notice-detail").firstMatch
        scroll(to: notice)
        XCTAssertTrue(notice.isHittable)
        XCTAssertFalse(detail.exists)
        let noticeClosed = notice.frame
        if !dark { repeatNoticeTaps(notice, detail) }
        let before = "frame \(notice.frame) hittable \(notice.isHittable) value \(String(describing: notice.value)) label \(notice.label)"
        notice.tap()
        let opened = detail.appears(timeout: 5)
        if !opened {
            // Diagnostic for #972: what the screen and the hierarchy show when the tap opens nothing.
            let after = "frame \(notice.frame) exists \(notice.exists) hittable \(notice.isHittable) value \(String(describing: notice.value)) label \(notice.label)"
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "notice-not-open-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
            let tree = XCTAttachment(string: "before: \(before)\nafter: \(after)\n\n\(app.debugDescription)")
            tree.name = "notice-hierarchy-\(name)"
            tree.lifetime = .keepAlways
            add(tree)
            print("DIAG972 \(name) before: \(before)")
            print("DIAG972 \(name) after: \(after)")
            print("DIAG972 \(name) hierarchy:\n\(app.debugDescription)")
        }
        XCTAssertTrue(opened)
        attach("parity-notice-\(name)")
        // Closing it again restores the same height.
        notice.tap()
        XCTAssertTrue(detail.vanishes(timeout: 5))
        XCTAssertEqual(notice.frame.height, noticeClosed.height, accuracy: 0.5, "the closed notice row is as tall as before")

        // The reply: heading, list, table, code block and quote.
        // The block's label and its Copy button both carry the identifier, so the first one stands for the block.
        let code = any("code-block").firstMatch
        scroll(to: code)
        XCTAssertTrue(code.exists)
        attach("parity-reply-\(name)")

        // The tool run: one folded line, three steps when opened.
        let steps = any("tool-steps-f-t1").firstMatch
        let step3 = any("tool-step-f-t3").firstMatch
        scroll(to: steps)
        XCTAssertTrue(steps.isHittable)
        XCTAssertTrue(steps.label.contains("Ran 1 command"), "the folded line counts the steps: \(steps.label)")
        // The automation row and the tool row sit on one leading edge, with the same height.
        let stepsClosed = steps.frame
        XCTAssertEqual(noticeClosed.minX, stepsClosed.minX, accuracy: 0.5, "the notice and tool rows share a leading edge")
        XCTAssertEqual(noticeClosed.height, stepsClosed.height, accuracy: 0.5, "the notice and tool rows are equally tall")
        // A tap on a row that has only just stopped scrolling can arrive before the list settles and open nothing. Tap again until it opens.
        for _ in 1...3 where !step3.exists {
            steps.tap()
            _ = step3.appears(timeout: 3)
        }
        XCTAssertTrue(step3.exists, "the steps open: \(steps.frame)")
        attach("parity-tools-\(name)")

        // At the top of the chat the oldest message sits below the navigation bar, not behind it. The list runs under the bar,
        // so this is the list's top inset at work.
        let oldest = any("bubble-f-user")
        var swipes = 0
        while !oldest.exists, swipes < 12 {
            transcript.swipeDown(velocity: .fast)
            swipes += 1
        }
        for _ in 1...2 { transcript.swipeDown(velocity: .fast) }
        XCTAssertTrue(oldest.exists, "the oldest message can be scrolled to")
        XCTAssertTrue(oldest.isHittable, "the oldest message is not behind the navigation bar")
        XCTAssertGreaterThanOrEqual(oldest.frame.minY, app.navigationBars.firstMatch.frame.maxY + 4, "the oldest message starts a row gap below the navigation bar: \(oldest.frame)")
        attach("parity-oldest-at-top-\(name)")
    }

    // S2
    func testAReplyGrowsInPlaceAndTheTranscriptFollowsUnlessTheReaderScrolledUp() {
        server.chat.items = (1...30).map { RemoteChatItem(id: "old-\($0)", kind: $0 % 2 == 0 ? "assistant" : "user", date: Date(), text: "Earlier message number \($0)") }
        server.chat.runStarted = Date().addingTimeInterval(-9)
        pair()
        openChat()
        XCTAssertTrue(any("bubble-old-30").appears(timeout: 20))
        // The Mac announces a turn with chat.state, then streams chat.item events.
        server.chat.running = true
        server.chat.state = "running"
        server.publish(RemoteEvent.chatState)
        server.streamChunk(item: "m-stream", "First words. ")
        XCTAssertTrue(any("stop-button").appears(timeout: 10), "Stop shows while the turn runs")
        XCTAssertTrue(any("running-row").vanishes(timeout: 10), "the working row hides while reply text streams")
        for index in 1...40 { server.streamChunk(item: "m-stream", "word\(index) ") }
        let bubble = any("bubble-m-stream")
        XCTAssertTrue(bubble.appears(timeout: 10))
        // The bubble exists after the first chunk. The other 40 are still on their way, so wait for the last one.
        XCTAssertTrue(bubble.labelContains("word40", timeout: 30), "the reply grew in place: \(bubble.label)")
        XCTAssertTrue(bubble.isHittable, "a reader at the end follows the stream")
        XCTAssertFalse(jump.exists)
        attach("stream-following")

        // Scroll up, stream more: the view stays put and offers the jump.
        transcript.swipeDown(velocity: .fast)
        transcript.swipeDown(velocity: .fast)
        XCTAssertFalse(bubble.isHittable)
        for index in 41...80 { server.streamChunk(item: "m-stream", "word\(index) ") }
        XCTAssertTrue(jump.appears(timeout: 10), "new text below a reader who scrolled up shows Jump to latest")
        XCTAssertFalse(bubble.isHittable, "the transcript stays where the reader left it")
        attach("stream-scrolled-up")
        jump.tap()
        XCTAssertTrue(jump.vanishes(timeout: 5))
        XCTAssertTrue(bubble.isHittable)
        server.finishTurn()
        XCTAssertTrue(any("stop-button").vanishes(timeout: 10))
        XCTAssertTrue(any("running-row").vanishes(timeout: 10))
    }
}
