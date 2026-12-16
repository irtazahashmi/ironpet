import IronPetKit
import XCTest

/// A saved session of 300 messages, one the Mac does not have open, opens on its newest page and loads the page before it at the top,
/// in the chat of a session and in the thread reader.
final class ThreadPagingUITests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        var chat = server.chat
        chat.threadID = "other"
        chat.items = [RemoteChatItem(id: "o1", kind: "user", text: "Something else")]
        server.chat = chat
        server.chatThreads = [RemoteChatThread(id: "th-1", title: "A long saved chat", folderLabel: "ironpet")]
        server.setThreadItems((1...300).map {
            RemoteChatItem(id: Self.uuid($0), kind: $0 % 2 == 0 ? "assistant" : "user", date: Date(timeIntervalSince1970: 1_700_000_000 + Double($0)),
                           text: "Message \($0) of a long saved chat")
        }, for: "th-1")
    }

    override func tearDown() { server.stop() }

    private static func uuid(_ n: Int) -> String { String(format: "C0C0A000-0000-4000-8000-%012d", n) }
    private func bubble(_ app: XCUIApplication, _ n: Int) -> XCUIElement { app.descendants(matching: .any)["bubble-\(Self.uuid(n))"].firstMatch }
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// One message that is built and fully on screen between the bars, with its identifier and frame. A cell the list keeps under the
    /// composer is built too, and XCUI gives it an infinite frame.
    private func someVisibleBubble(_ app: XCUIApplication) -> (id: String, frame: CGRect)? {
        let window = app.windows.firstMatch.frame
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-'"))
        // The table lists rows it has not built too, and a frame read through the index is empty. The frame of an element found by its
        // identifier is the real one, so the identifiers come from the list and the frames from a second lookup.
        let ids = (0..<min(bubbles.count, 60)).map { bubbles.element(boundBy: $0).identifier }
        for id in ids where !id.isEmpty {
            let frame = element(app, id).frame
            if frame.minY.isFinite, frame.maxY.isFinite, frame.height > 0, frame.minY >= 160, frame.maxY <= window.height - 260 { return (id, frame) }
        }
        return nil
    }

    /// Short messages sit close together. Rows measured next to the status bar once came out 60 pt too tall, which left a wide band between
    /// one-line messages and under the last one.
    private func assertShortMessagesSitCloseTogether(_ app: XCUIApplication) {
        let newest = bubble(app, 300), before = bubble(app, 299)
        XCTAssertTrue(newest.exists && before.exists)
        let (a, b) = (before.frame, newest.frame)
        guard a.minY.isFinite, b.minY.isFinite else { return XCTFail("messages 299 and 300 have no frame: \(a), \(b)") }
        XCTAssertLessThan(b.minY - a.minY, 150, "message 300 starts \(b.minY - a.minY) pt below message 299, which is one line of text")
    }

    /// Drags down until the Mac has been asked for the page before message 251, then checks that the list kept message 251, the one
    /// the reader was looking at, where it was and put the older page above it.
    private func scrollToLoadOlder(_ app: XCUIApplication) {
        let asked = { self.server.requests.contains { $0.path == "/v1/chat/threads/th-1" && $0.query.contains("before=\(Self.uuid(251))") } }
        var drags = 0
        let window = app.windows.firstMatch.frame
        // Each drag moves the list by the distance the finger moves (0.45 of the screen). A message on screen before a drag moves about that far,
        // also in the drag that brings the older page in. A jump to the top of the new page would put it thousands of points off, or
        // off the screen.
        let dragDistance = window.height * 0.45
        while !asked(), drags < 32 {
            let before = someVisibleBubble(app)
            if before == nil, !asked() { XCTFail("no message is fully on screen before drag \(drags + 1), so its position cannot be checked") }
            // A drag from the middle of the screen to its lower part scrolls the list under it, in the chat and in the reader sheet.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)), withVelocity: .slow, thenHoldForDuration: 0.4)
            drags += 1
            if let before {
                let moved = element(app, before.id)
                // While the older page goes in, the accessibility tree of the table lags behind the screen: for a moment XCUI reads the
                // frame of a row from before the list put it back, or an empty one. The screen itself is right (the list keeps the row
                // where it was), and the tree catches up within a few seconds. The position is the one two reads in a row agree on.
                // A read counts only when the frame is finite, not empty and not at the origin: a frame at (0, 0) is a cell the table has
                // not placed yet, and no message is drawn there. It is "not read", never a position. The frame is read once per call.
                let none = CGRect(x: CGFloat.infinity, y: CGFloat.infinity, width: 0, height: 0)
                let read = { () -> CGRect in
                    guard moved.exists else { return none }
                    let f = moved.frame
                    return f.minX.isFinite && f.minY.isFinite && !f.isEmpty && !(f.minX == 0 && f.minY == 0) ? f : none
                }
                var frame = none
                var previous = read()
                let settled = Date().addingTimeInterval(20)
                while Date() < settled {
                    let again = read()
                    if again.minY.isFinite, previous.minY.isFinite, abs(again.minY - previous.minY) < 0.5 { frame = again; break }
                    if again.minY.isFinite { previous = again }
                    usleep(200_000)
                }
                let expected = before.frame.minY + dragDistance
                if frame.minY.isFinite {
                    let delta = frame.minY - before.frame.minY
                    // The finger moves the list by a little less than its own travel (the drag starts after a few points of slop and
                    // lifts at a slow speed). In the drag that brings the older page in, the list puts the message back where it was, so it may not move
                    // at all. It never moves the other way. Rows that come in from above are measured as they show, so a few of them can push
                    // the message down by a row or two more. A jump to the top of the new page is 50 rows.
                    // Only the drag that asks for the older page may leave the message where it was, because the list holds it in place then.
                    let lowest = asked() ? -2 : dragDistance * 0.25
                    XCTAssertTrue((lowest...dragDistance + 300).contains(delta), "\(before.id) moved with the finger in drag \(drags), also when the older page went in, by \(delta) pt for a drag of \(dragDistance)")
                } else {
                    let built = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-'")).allElementsBoundByIndex.map { "\($0.identifier.suffix(3)) \($0.frame.minY)" }
                    XCTAssertGreaterThan(expected, window.height - 250, "\(before.id) is gone from the screen after drag \(drags), at \(expected) it would show; asked \(asked()), built: \(built), moved frame \(frame)")
                }
            }
        }
        XCTAssertTrue(asked(), "the page before message 251 is asked for when the top shows")
        // The older page is in once the message right above 251 shows.
        XCTAssertTrue(bubble(app, 250).appears(timeout: 10), "the last message of the older page shows above message 251")
        let held = bubble(app, 251)
        XCTAssertTrue(held.exists, "message 251, which the reader was looking at, is still there")
        let first = held.frame
        XCTAssertTrue(app.windows.firstMatch.frame.intersects(first) && first.minY >= 0, "message 251 is still on screen after the older page went in, at \(first)")
        usleep(1_000_000)
        XCTAssertEqual(held.frame.minY, first.minY, accuracy: 2, "message 251 does not move after the older page went in")
    }

    // S2: the session as a chat.
    func testASavedSessionOpensOnItsNewestPageAndLoadsOlderMessagesAtTheTop() {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-mac-url", server.baseURL.absoluteString, "--preview-mac-token", server.token]
        app.launch()
        let more = element(app, "chat-more-button")
        XCTAssertTrue(more.appears(timeout: 15))
        more.tap()
        let chats = element(app, "threads-button")
        XCTAssertTrue(chats.becomesHittable(timeout: 5))
        chats.tap()
        let row = element(app, "session-th-1")
        XCTAssertTrue(row.appears(timeout: 10))
        row.tap()
        XCTAssertTrue(element(app, "mac-session-chat").appears(timeout: 10))

        XCTAssertTrue(bubble(app, 300).appears(timeout: 20), "the newest message is on screen")
        XCTAssertFalse(bubble(app, 200).exists, "only the newest page is read")
        XCTAssertTrue(server.requests.contains { $0.path == "/v1/chat/threads/th-1" && $0.query.contains("limit=50") }, "the Mac was asked for one page")
        attach(app, "session-newest")
        assertShortMessagesSitCloseTogether(app)

        scrollToLoadOlder(app)
        attach(app, "session-older-loaded")
    }
}
