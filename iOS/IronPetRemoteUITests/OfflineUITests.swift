import IronPetKit
import XCTest

/// #1315: a paired phone works with its server away. The phone syncs once, the server stops, the app is closed and opened again, and every
/// tab reads the phone's copy. Tasks added and finished while the server is away show at once, survive another relaunch and reach the
/// server once when it is back, without a tap. The states of the chat are unit tests (`OneAppModeTests`, `StandaloneMacChatTests`).
final class OfflineUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func prefixed(_ prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    private func openTab(_ name: String) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.appears(timeout: 20), "the \(name) tab is there")
        tab.tap()
    }

    private func openMore(_ entry: String) {
        openTab("More")
        let row = app.buttons[entry]
        XCTAssertTrue(row.appears(timeout: 10), "\(entry) is in More")
        row.tap()
    }

    /// Closes the app and opens it again with the pairing kept: `--reset-credentials` is left out, or the launch would wipe it.
    private func relaunch() {
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Inbox"].appears(timeout: 20), "the app opens on its tabs")
    }

    private func task(_ title: String) -> XCUIElement {
        app.staticTexts[title]
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Changes of this phone in the server's log, by record and field.
    private func phoneChanges(_ type: String, field: String? = nil) -> [Change] {
        server.syncLog.all.filter { $0.recordType == type && $0.nodeID != MockIronPetServer.macNode && (field == nil || $0.field == field) }
    }

    func testAPairedPhoneWorksWithTheServerAwayAndSyncsBackOnce() {
        server.syncLog.logDevice(name: server.macName)
        server.syncLog.addInboxItem(id: "s-send", title: "Send the notes to Bo")
        server.syncLog.addInboxItem(id: "s-water", title: "Water the plants")
        server.syncLog.addMemoryPage(id: "e-oslo", type: "project", name: "Oslo trip", ref: "page_0510a0")
        server.syncLog.addMemoryFact(page: "e-oslo", ref: "claim-ferry", text: "Book the ferry on Friday")
        server.syncLog.addMeeting(ref: "meeting_aa11bb22cc33", title: "Planning sync", transcript: "We agreed to ship on Friday.", summary: "Ship on Friday.")
        server.syncLog.addSession(id: "mac-thread-1", title: "Plan the week", lines: [
            .init(role: .user, text: "What is on today?"), .init(role: .assistant, text: "Two meetings and a review."),
        ])

        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        openTab("Inbox")
        XCTAssertTrue(task("Send the notes to Bo").appears(timeout: 30), "the first sync brought the inbox items")
        XCTAssertTrue(task("Water the plants").exists)

        // S1: the server goes away and the app is opened again.
        server.stop()
        relaunch()
        openTab("Inbox")
        XCTAssertTrue(task("Send the notes to Bo").appears(timeout: 20), "the Inbox shows the synced items with the server away")
        XCTAssertTrue(any("network-strip").appears(timeout: 30), "the strip shows")
        XCTAssertTrue(app.staticTexts["Can't reach your Mac"].appears(timeout: 10))
        attach("inbox-offline")

        openMore("more-memory")
        XCTAssertTrue(prefixed("memory-row-").appears(timeout: 10), "Memory lists the synced page")
        // S6: a search for a word of a synced fact shows the page.
        attach("memory-offline")
        let search = app.searchFields.firstMatch
        // The strip pushes the list up, which hides the search field above the first row. Pulling the list down brings it back.
        var pulls = 0
        while !search.isHittable, pulls < 4 {
            prefixed("memory-row-").swipeDown()
            pulls += 1
        }
        XCTAssertTrue(search.becomesHittable(timeout: 5), "Memory has a search field")
        search.tap()
        search.typeText("ferry")
        XCTAssertTrue(app.staticTexts["Oslo trip"].appears(timeout: 10), "the page with the fact shows from the phone's copy")
        attach("memory-search-offline")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        openMore("more-meetings")
        XCTAssertTrue(app.staticTexts["Planning sync"].appears(timeout: 10), "Meetings lists the synced meeting")
        attach("meetings-offline")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // S5: the Chats list opens the saved session with its messages.
        openTab("Chat")
        let menu = any("chat-more-button")
        XCTAssertTrue(menu.appears(timeout: 20), "the chat screen shows")
        menu.tap()
        let chats = any("threads-button")
        XCTAssertTrue(chats.becomesHittable(timeout: 5))
        chats.tap()
        let session = any("session-mac-thread-1")
        XCTAssertTrue(session.appears(timeout: 10), "the Chats list has the server's session")
        session.tap()
        XCTAssertTrue(app.staticTexts["Two meetings and a review."].appears(timeout: 10), "the messages saved last time show")
        XCTAssertFalse(any("load-error").exists, "no full-page error covers the saved messages")
        attach("chat-offline")

        // S2: add a task and finish another one with the server away.
        openTab("Inbox")
        any("inbox-add-bar").tap()
        let title = app.textFields["inbox-add-title"]
        XCTAssertTrue(title.appears(timeout: 5))
        title.tap()
        title.typeText("Call the plumber")
        any("inbox-add-save").tap()
        XCTAssertTrue(task("Call the plumber").appears(timeout: 10), "the new task shows at once")
        any("done-s-water").tap()
        // A finished task stays in its place, crossed out, until the visit ends. Its checkbox then reads Reopen.
        XCTAssertTrue(pollUntil(timeout: 10) { self.any("done-s-water").label == "Reopen" }, "the finished task shows ticked, with a Reopen checkbox")
        XCTAssertTrue(task("Water the plants").exists, "the finished task stays in the list, crossed out")

        relaunch()
        openTab("Inbox")
        XCTAssertTrue(task("Call the plumber").appears(timeout: 20), "the new task is still there after another relaunch")
        XCTAssertTrue(task("Send the notes to Bo").exists)
        // The visit ended at the relaunch, so the task is no longer an open row with a checkbox. It can show in Resolved today.
        XCTAssertFalse(any("done-s-water").exists, "the finished task is still done")
        XCTAssertTrue(phoneChanges("inbox_item").isEmpty, "nothing reached the server while it was away")

        // S3: the server comes back on the same port. Each change arrives once, within the sync loop's interval of 60 s.
        XCTAssertNoThrow(try server.start(), "the server starts again on its port")
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, phoneChanges("inbox_item", field: "title").isEmpty || phoneChanges("inbox_item").filter({ $0.recordID == "s-water" }).isEmpty {
            usleep(1_000_000)
        }
        let titles = phoneChanges("inbox_item", field: "title")
        XCTAssertEqual(titles.count, 1, "the new task reached the server once")
        XCTAssertEqual(titles.first?.value.contains("Call the plumber"), true)
        let done = phoneChanges("inbox_item").filter { $0.recordID == "s-water" }
        XCTAssertFalse(done.isEmpty, "the done change reached the server")
        // A later run has nothing to send, so no change shows twice.
        sleep(65)
        XCTAssertEqual(phoneChanges("inbox_item", field: "title").count, 1, "the new task was not sent again")
        XCTAssertEqual(phoneChanges("inbox_item").filter { $0.recordID == "s-water" }.count, done.count, "the done change was not sent again")
        XCTAssertTrue(any("network-strip").vanishes(timeout: 30), "the strip hides once the server answers")
    }
}
