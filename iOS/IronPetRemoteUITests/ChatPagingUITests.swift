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
        app.buttons["pair-button"].tap()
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

    /// One message that is built and on screen, with its identifier and frame.
    private func someVisibleBubble() -> (id: String, frame: CGRect)? {
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-'")).firstMatch
        return bubble.exists ? (bubble.identifier, bubble.frame) : nil
    }

    func testALongChatOpensOnItsNewestPageAndLoadsTheOlderPageAtTheTop() {
        server.chat.items = (1...300).map { RemoteChatItem(id: "p-\($0)", kind: $0 % 2 == 0 ? "assistant" : "user", date: Date(), text: "Message \($0) of a long chat") }
        server.chat.state = "done"
        pair()
        openChat()
        XCTAssertTrue(any("bubble-\(bubbleID("p-300"))").appears(timeout: 20), "the newest message is on screen")
        XCTAssertFalse(any("bubble-\(bubbleID("p-200"))").exists, "only the newest page is read at launch")
        if surface == .mac { XCTAssertTrue(server.requests.contains { $0.path == "/v1/chat/current" && $0.query.contains("limit=50") }, "the first read asks for the newest page") }
        attach("paging-newest")

        // Scrolling up reaches the top of the loaded page, then the page before it loads. The list keeps the message the reader was
        // looking at where it was, so p-251, the oldest message of the first page, is still on screen and p-250 sits right above it.
        let justAbove = any("bubble-\(bubbleID("p-250"))")
        let window = app.windows.firstMatch.frame
        // Each drag moves the list by the distance the finger moves. A message on screen before a drag moves about that far,
        // also in the drag that brings the older page in. A jump to the top of the new page would put it thousands of points off, or
        // off the screen.
        let dragDistance = window.height * 0.4
        var swipes = 0
        while !justAbove.exists, swipes < 40 {
            let before = someVisibleBubble()
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)), withVelocity: .slow, thenHoldForDuration: 0.4)
            swipes += 1
            let moved = any(before?.id ?? "")
            if let before {
                let expected = before.frame.minY + dragDistance
                if moved.exists {
                    let delta = moved.frame.minY - before.frame.minY
                    // The finger moves the list by a little less than its own travel (the drag starts after a few points of slop and
                    // lifts at a slow speed). Rows that come in from above are measured as they show, so a few of them can push
                    // the message down by a row or two more. A jump to the top of the new page is 50 rows.
                    XCTAssertTrue((dragDistance * 0.25...dragDistance + 300).contains(delta), "\(before.id) moved with the finger in drag \(swipes), also when the older page went in, by \(delta) pt for a drag of \(dragDistance)")
                } else {
                    // It may have left the screen at the bottom. Anywhere else, the list jumped.
                    XCTAssertGreaterThan(expected, window.height - 250, "\(before.id) is gone from the screen after drag \(swipes), at \(expected) it would show")
                }
            }
        }
        XCTAssertTrue(justAbove.appears(timeout: 10), "the page above the newest one loads when the top shows")
        if surface == .mac { XCTAssertTrue(server.requests.contains { $0.query.contains("before=p-251") }, "the phone asked for the page before its oldest message") }
        let held = any("bubble-\(bubbleID("p-251"))")
        XCTAssertTrue(held.exists, "the message the reader was looking at is still there")
        let first = held.frame
        XCTAssertTrue(window.intersects(first) && first.minY >= 0, "p-251 is still on screen after the older page went in, at \(first)")
        usleep(1_000_000)
        XCTAssertEqual(held.frame.minY, first.minY, accuracy: 2, "p-251 does not move after the older page went in")
        // The older page is reachable: scrolling on reaches its first message.
        let oldest = any("bubble-\(bubbleID("p-201"))")
        swipes = 0
        while !oldest.exists, swipes < 20 {
            app.descendants(matching: .any)["transcript"].firstMatch.swipeDown(velocity: .fast)
            swipes += 1
        }
        XCTAssertTrue(oldest.appears(timeout: 10), "the older page can be scrolled to")
        attach("paging-older-loaded")
    }
}
