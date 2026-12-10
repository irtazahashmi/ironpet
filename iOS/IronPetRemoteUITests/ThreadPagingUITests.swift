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

    /// Drags down until the Mac has been asked for the page before message 251. The list may jump when that page goes in; keeping the
    /// position is the job of the follow-up task that replaces the list.
    private func scrollToLoadOlder(_ app: XCUIApplication) {
        let asked = { self.server.requests.contains { $0.path == "/v1/chat/threads/th-1" && $0.query.contains("before=\(Self.uuid(251))") } }
        var drags = 0
        while !asked(), drags < 12 {
            // A drag from the middle of the screen to its lower part scrolls the list under it, in the chat and in the reader sheet.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
            drags += 1
        }
        XCTAssertTrue(asked(), "the page before message 251 is asked for when the top shows")
        // The older page is on screen once one of its messages shows.
        let deadline = Date().addingTimeInterval(10)
        while !(201...250).contains(where: { bubble(app, $0).exists }), Date() < deadline { usleep(200_000) }
        XCTAssertTrue((201...250).contains { bubble(app, $0).exists }, "a message of the older page shows")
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

        scrollToLoadOlder(app)
        attach(app, "session-older-loaded")
    }

    // S5: the thread reader sheet.
    func testTheThreadReaderOpensOnTheNewestMessagesAndLoadsOlderOnesAtTheTop() {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        let more = element(app, "chat-more-button")
        XCTAssertTrue(more.appears(timeout: 20))
        more.tap()
        let chats = element(app, "threads-button")
        XCTAssertTrue(chats.becomesHittable(timeout: 5))
        chats.tap()
        let row = element(app, "thread-th-1")
        XCTAssertTrue(row.appears(timeout: 10))
        row.tap()

        XCTAssertTrue(bubble(app, 300).appears(timeout: 20), "the reader opens on the newest messages")
        XCTAssertFalse(bubble(app, 200).exists, "the reader read one page")
        attach(app, "reader-newest")

        scrollToLoadOlder(app)
        attach(app, "reader-older-loaded")
    }
}
