import IronPetKit
import XCTest

/// Sync step 4d in the simulator, with the sample sessions of `--preview-sessions`: the Chats list with every device's sessions
/// (mockup 01a), a session of an unreachable or unpaired Mac read-only (mockup 03), and a session of a reachable Mac as a chat with that
/// Mac (mockup 02). Each test keeps screenshots to compare with the mockups.
final class DeviceSessionsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opens the Chats list from the menu of the screen that shows: the shared chat screen of a phone session, or the read-only view of
    /// another device's session.
    private func openChats(_ app: XCUIApplication) {
        let shared = element(app, "chat-more-button"), readOnly = element(app, "standalone-menu")
        // One poll for either screen. Waiting 15 s for the shared chat screen first cost the full 15 s whenever a read-only view was open.
        XCTAssertTrue(pollUntil(timeout: 15) { shared.exists || readOnly.exists }, "a chat screen or a read-only session shows")
        let onShared = shared.exists
        (onShared ? shared : readOnly).tap()
        let chats = element(app, onShared ? "threads-button" : "standalone-history-button")
        XCTAssertTrue(chats.becomesHittable(timeout: 5))
        chats.tap()
        XCTAssertTrue(element(app, "standalone-history").appears(timeout: 5))
    }

    /// Scenarios 2, 3 and 4 of the brief: the list labels each device's open chat, and a
    /// session of an unreachable or unpaired Mac is read-only with its notice; New chat starts a phone session.
    func testTheChatsListAndAReadOnlySession() {
        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-mac-unreachable"]
        app.launch()
        openChats(app)
        XCTAssertTrue(element(app, "session-th-1").appears(timeout: 5))
        XCTAssertTrue(element(app, "session-th-1").label.contains("MacBook Pro"), "Mac A's open chat carries its name")
        XCTAssertFalse(element(app, "session-mac-a-old").label.contains("MacBook Pro"), "an older session of Mac A does not")
        XCTAssertTrue(element(app, "session-phone-1").exists)
        XCTAssertTrue(element(app, "session-mac-b-1").exists)
        screenshot(app, "01a-chats")

        element(app, "session-th-1").tap()
        let notice = element(app, "session-notice")
        XCTAssertTrue(notice.labelContains("MacBook Pro is unreachable since", timeout: 5), notice.label)
        XCTAssertTrue(notice.label.contains("This chat is read-only."))
        XCTAssertTrue(element(app, "synced-image-placeholder").exists, "the screenshot stays on the Mac")
        screenshot(app, "03-offline-session")

        openChats(app)
        element(app, "session-mac-b-1").tap()
        XCTAssertTrue(element(app, "session-notice").labelContains("is not paired with this iPhone", timeout: 5))

        element(app, "session-new-chat").tap()
        XCTAssertTrue(element(app, "session-notice").vanishes(timeout: 5))
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 5), "New chat starts a phone session in the shared chat screen")
    }

    /// Scenario 1 of the brief: a session of a reachable Mac opens as a chat with that Mac. A message goes into the session by id and the
    /// menu's header names the session's device.
    func testAReachableMacsSessionIsAChatWithThatMac() throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        var chat = server.chat
        chat.threadID = "other"
        server.chat = chat
        server.chatThreads = [RemoteChatThread(id: "th-1", title: "Fix outbox delete flake", folderLabel: "ironpet")]
        server.setThreadItems([
            RemoteChatItem(id: "C0C0A000-0000-4000-8000-000000000001", kind: "user", date: Date().addingTimeInterval(-120), origin: "ios",
                           text: "Go through the review comments on PR #631 and group them"),
            RemoteChatItem(id: "C0C0A000-0000-4000-8000-000000000002", kind: "assistant", date: Date().addingTimeInterval(-60),
                           text: "Three groups: naming, tests and docs."),
        ], for: "th-1")

        let app = XCUIApplication()
        app.launchArguments = ["--preview-sessions", "--preview-mac-url", server.baseURL.absoluteString, "--preview-mac-token", server.token]
        app.launch()
        openChats(app)
        element(app, "session-th-1").tap()
        XCTAssertTrue(element(app, "mac-session-chat").appears(timeout: 10))
        XCTAssertTrue(app.staticTexts["Three groups: naming, tests and docs."].appears(timeout: 10))

        let input = element(app, "chat-input")
        XCTAssertTrue(input.appears(timeout: 5))
        input.tap()
        input.typeText("Yes, open it as a draft")
        element(app, "send-button").tap()
        let deadline = Date().addingTimeInterval(10)
        while server.sessionSends.isEmpty, Date() < deadline { usleep(200_000) }
        XCTAssertEqual(server.sessionSends.map(\.thread), ["th-1"])
        XCTAssertEqual(server.sessionSends.first?.text, "Yes, open it as a draft")

        element(app, "chat-more-button").tap()
        XCTAssertTrue(element(app, "chat-session-device").appears(timeout: 5))
        XCTAssertTrue(element(app, "chat-session-title").labelContains("Fix outbox delete flake", timeout: 5))
        screenshot(app, "02-mac-session")

        // #927 part 1b: the Chats list also starts a chat on the Mac and opens the Mac's own chat, with no session behind it.
        // The menu of the session is still open, with Chats in it.
        element(app, "threads-button").tap()
        XCTAssertTrue(element(app, "standalone-history").appears(timeout: 5))
        tapRow(app, "standalone-new-mac-chat-dev-a-mac")
        XCTAssertTrue(element(app, "mac-own-chat").appears(timeout: 10), "a new chat on the Mac opens the Mac's own chat")
        XCTAssertTrue(server.requests.contains { $0.method == "POST" && $0.path == "/v1/chat/new" }, "the Mac was asked for a new chat")
        let ownInput = element(app, "chat-input")
        XCTAssertTrue(ownInput.appears(timeout: 5))
        ownInput.tap()
        ownInput.typeText("Start from the naming group")
        element(app, "send-button").tap()
        XCTAssertTrue(app.staticTexts["Start from the naming group"].appears(timeout: 10), "the turn shows in the Mac's chat")

        // Leave for the session, then come back to the Mac's own chat from the list.
        openChats(app)
        tapRow(app, "session-th-1")
        XCTAssertTrue(element(app, "mac-session-chat").appears(timeout: 10))
        XCTAssertTrue(element(app, "mac-own-chat").vanishes(timeout: 5))
        openChats(app)
        tapRow(app, "standalone-open-mac-chat-dev-a-mac")
        XCTAssertTrue(element(app, "mac-own-chat").appears(timeout: 10), "the Mac's chat opens again from the list")
        XCTAssertTrue(app.staticTexts["Start from the naming group"].appears(timeout: 10), "it is the same chat")
    }

    /// Taps a row of the Chats list, scrolling a bounded number of times until it can be hit.
    private func tapRow(_ app: XCUIApplication, _ id: String) {
        let row = element(app, id)
        var swipes = 0
        while !row.isHittable, swipes < 5 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(row.becomesHittable(timeout: 5), "\(id) is on the Chats list")
        row.tap()
    }
}
