import IronPetKit
import XCTest

/// A long chat opens on its newest 50 messages, and the page before them loads when the reader scrolls to the top.
class ChatPagingUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func pair() {
        if surface == .phone { app.launchPhoneSession(items: server.chat.items); return }
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
    }

    private func openChat() {
        if surface == .phone { return }
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    /// The chat the steps run on. A subclass sets `.phone`.
    var surface: ChatSurface { .mac }
    func bubbleID(_ id: String) -> String { surface == .phone ? PhoneChatFixture.uuid(id) : id }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// One message that is built and on screen, with its identifier and frame. It lies fully between the bars, because the frame of a
    /// row that is cut off at an edge is not where the row sits.
    private func someVisibleBubble() -> (id: String, frame: CGRect)? {
        let window = app.windows.firstMatch.frame
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-'")).allElementsBoundByIndex
        // The identifier and the frame come from one snapshot. Read one after the other through the index, the list can scroll between the
        // two reads and give a message the frame of another one.
        for bubble in bubbles {
            guard let snapshot = try? bubble.snapshot() else { continue }
            let frame = snapshot.frame
            if frame.minY > 150, frame.maxY < window.height - 200 { return (snapshot.identifier, frame) }
        }
        return nil
    }

    /// Every row the transcript shows on screen: messages, the "Ran N commands" rows and image attachments, with their frames.
    private func visibleRows() -> [(id: String, frame: CGRect)] {
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-' OR identifier BEGINSWITH 'tool-steps-' OR identifier BEGINSWITH 'photo-' OR identifier BEGINSWITH 'chip-'"))
        return rows.allElementsBoundByIndex.compactMap { element -> (id: String, frame: CGRect)? in
            guard let snapshot = try? element.snapshot(), !snapshot.frame.isEmpty else { return nil }
            return (snapshot.identifier, snapshot.frame)
        }
    }

    /// No row is drawn over another one. The frame of a row is where its content is drawn, so a cell that is too short for its row
    /// shows as two frames that overlap.
    private func assertNoRowsOverlap(_ context: String) {
        let rows = visibleRows()
        for (index, a) in rows.enumerated() {
            for b in rows[(index + 1)...] where a.id != b.id {
                let shared = a.frame.intersection(b.frame)
                XCTAssertFalse(!shared.isNull && shared.height > 1 && shared.width > 1, "\(a.id) \(a.frame) and \(b.id) \(b.frame) overlap \(context)")
            }
        }
    }

    /// A PNG of a Mac screenshot, wide or tall, for the images of a long chat.
    private func screenshotData(_ size: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testALongChatOpensOnItsNewestPageAndLoadsTheOlderPageAtTheTop() {
        // Most rows are messages. Every 11th is a tool step, which the transcript folds into a "Ran N commands" row, and on the Mac
        // surface every 13th is a screenshot the phone fetches after the row is built. The ids the steps below wait for stay messages.
        let shots = surface == .mac
        server.chat.items = (1...300).map { number -> RemoteChatItem in
            let id = "p-\(number)"
            if number % 11 == 0 { return RemoteChatItem(id: id, kind: "tool", date: Date(), text: "Ran step \(number)", ok: true) }
            if shots, number % 13 == 0 {
                let name = "ab12cd\(number % 100)-Screen \(number).png"
                server.setChatImage(screenshotData(number % 2 == 0 ? CGSize(width: 1200, height: 800) : CGSize(width: 600, height: 900)), for: id)
                return RemoteChatItem(id: id, kind: "screenshot", date: Date(), fileName: name, isImage: true)
            }
            // Assistant messages are long, with a list and a few paragraphs, as the agent's replies are. They are several times
            // taller than the estimate the list starts with, so measuring them moves the rows around the reader.
            let long = "Message \(number) of a long chat. I noted that these probably came with the new recycling transcript and the chat paging, and the rows around it change height while the reader scrolls.\n\n1. The typing dots are centered instead of lined up on the left with the messages.\n2. The scroll bar on the right side does not span the full height of the chat.\n3. After a window resize, messages keep their old width until you scroll.\n\nChat issues go first in the work queue, so it would have started the next run. To stop that, a label was added to the issue and the queue changed to skip any issue with that label. When you want work to start, remove the label."
            return RemoteChatItem(id: id, kind: number % 2 == 0 ? "assistant" : "user", date: Date(), text: number % 2 == 0 ? long : "Message \(number) of a long chat")
        }
        server.chat.state = "done"
        pair()
        openChat()
        XCTAssertTrue(any("bubble-\(bubbleID("p-300"))").appears(timeout: 20), "the newest message is on screen")
        XCTAssertFalse(any("bubble-\(bubbleID("p-200"))").exists, "only the newest page is read at launch")
        if surface == .mac { XCTAssertTrue(server.requests.contains { $0.path == "/v1/chat/current" && $0.query.contains("limit=50") }, "the first read asks for the newest page") }
        attach("paging-newest")

        // The newest message ends above the composer, and stays above it when the draft grows to several lines.
        let newest = any("bubble-\(bubbleID("p-300"))")
        let composer = app.textViews["chat-input"]
        XCTAssertTrue(composer.appears(timeout: 10), "the composer is on screen")
        XCTAssertLessThanOrEqual(newest.frame.maxY, composer.frame.minY + 1, "the newest message \(newest.frame) sits above the composer \(composer.frame)")
        composer.tap()
        composer.typeText("one\ntwo\nthree\nfour")
        XCTAssertTrue(newest.appears(timeout: 10), "the newest message stays on screen while the draft grows")
        XCTAssertLessThanOrEqual(newest.frame.maxY, composer.frame.minY + 1, "the newest message \(newest.frame) sits above a four-line composer \(composer.frame)")
        attach("paging-newest-multiline-draft")
        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 18))
        // A drag down on the transcript dismisses the keyboard (interactive dismissal), so the drags below start with the keyboard down.
        app.descendants(matching: .any)["transcript"].firstMatch.swipeDown()

        // Scrolling up reaches the top of the loaded page, then the page before it loads. The list keeps the message the reader was
        // looking at where it was, so p-251, the oldest message of the first page, is still on screen and p-250 sits right above it.
        let justAbove = any("bubble-\(bubbleID("p-250"))")
        let window = app.windows.firstMatch.frame
        // Each drag moves the list by the distance the finger moves. A message on screen before a drag moves about that far,
        // also in the drag that brings the older page in. A jump to the top of the new page would put it thousands of points off, or
        // off the screen.
        let dragDistance = window.height * 0.4
        var swipes = 0
        while !justAbove.exists, swipes < 70 {
            let before = someVisibleBubble()
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)), withVelocity: .slow, thenHoldForDuration: 0.4)
            swipes += 1
            assertNoRowsOverlap("after drag \(swipes) up the loaded page")
            let moved = any(before?.id ?? "")
            if let before {
                let expected = before.frame.minY + dragDistance
                if moved.exists {
                    let delta = moved.frame.minY - before.frame.minY
                    // The finger moves the list by a little less than its own travel (the drag starts after a few points of slop and
                    // lifts at a slow speed). In the drag that brings the older page in, the list puts the message back where it was, so it may not move
                    // at all, and it never moves the other way. Rows that come in from above are measured as they show, so a few of them can push
                    // the message down by a row or two more. A jump to the top of the new page is 50 rows.
                    // The list may hold the message in place only in the drag that brings the older page in: the Mac was asked for it, or
                    // the first messages of the page are on screen.
                    let olderPageWentIn = (surface == .mac && server.requests.contains { $0.query.contains("before=") }) || (251...256).contains { any("bubble-\(bubbleID("p-\($0)"))").exists }
                    let lowest = olderPageWentIn ? -2 : dragDistance * 0.25
                    XCTAssertTrue((lowest...dragDistance + 300).contains(delta), "\(before.id) moved with the finger in drag \(swipes), also when the older page went in, by \(delta) pt for a drag of \(dragDistance)")
                } else {
                    // It may have left the screen at the bottom. Anywhere else, the list jumped.
                    XCTAssertGreaterThan(expected, window.height - 250, "\(before.id) is gone from the screen after drag \(swipes), at \(expected) it would show")
                }
            }
        }
        XCTAssertTrue(justAbove.appears(timeout: 10), "the page above the newest one loads when the top shows; after \(swipes) drags the rows on screen are \(visibleRows().map { "\($0.id.suffix(8)) \(Int($0.frame.minY))-\(Int($0.frame.maxY))" }), the loader asked for \(server.requests.filter { $0.query.contains("before=") }.count) older pages")
        if surface == .mac { XCTAssertTrue(server.requests.contains { $0.query.contains("before=p-251") }, "the phone asked for the page before its oldest message") }
        let held = any("bubble-\(bubbleID("p-251"))")
        XCTAssertTrue(held.exists, "the message the reader was looking at is still there")
        let first = held.frame
        XCTAssertTrue(window.intersects(first) && first.minY >= 0, "p-251 is still on screen after the older page went in, at \(first)")
        assertNoRowsOverlap("when the older page went in")
        // Rows of the older page measure as they build and screenshots load into their rows. The row under the reader stays put.
        usleep(2_500_000)
        XCTAssertEqual(held.frame.minY, first.minY, accuracy: 1, "p-251 does not move after the older page went in and its images loaded")
        assertNoRowsOverlap("after the older page and its images loaded")
        // The older page is reachable: scrolling on reaches its first message.
        let oldest = any("bubble-\(bubbleID("p-201"))")
        swipes = 0
        while !oldest.exists, swipes < 32 {
            app.descendants(matching: .any)["transcript"].firstMatch.swipeDown(velocity: .fast)
            swipes += 1
            assertNoRowsOverlap("after swipe \(swipes) through the older page")
        }
        XCTAssertTrue(oldest.appears(timeout: 10), "the older page can be scrolled to")
        attach("paging-older-loaded")
    }
}
