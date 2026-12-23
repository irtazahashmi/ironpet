import XCTest
import IronPetKit
@testable import IronPetRemote

/// A saved session opens on its newest page and loads the page before it on scroll. A Mac that does not page still shows the thread.
@MainActor
final class ThreadPagingTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        var chat = server.chat
        chat.threadID = "other"
        chat.items = [RemoteChatItem(id: "o1", kind: "user", text: "Something else")]
        server.chat = chat
        server.setThreadItems((1...120).map { RemoteChatItem(id: "t-\($0)", kind: "user", date: Date(), text: "t\($0)") }, for: "th-1")
    }

    override func tearDown() { server.stop() }

    private func client() -> IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token) }

    private func sessionModel() -> ChatModel {
        let client = client()
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ChatModel(client: client, events: events, session: "th-1", onUnauthorized: {})
    }

    private func poll(_ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// Waits until `value` is unchanged for 300 ms, so a read that a signal started has landed.
    private func settle(_ value: @MainActor () -> Int) async {
        var last = value()
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(10)
        while Date().timeIntervalSince(stableSince) < 0.3, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let now = value()
            if now != last { last = now; stableSince = Date() }
        }
    }

    private var threadReads: [MockIronPetServer.Recorded] { server.requests.filter { $0.path == "/v1/chat/threads/th-1" } }

    // S1, S2
    func testASavedSessionOpensOnOnePageAndScrollLoadsTheOnesBefore() async {
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        XCTAssertEqual(model.items.count, 50)
        XCTAssertEqual(model.items.last?.id, "t-120")
        XCTAssertTrue(model.hasOlderHistory)
        XCTAssertTrue(threadReads.allSatisfy { $0.query.contains("limit=50") }, "every read of the thread names a limit")

        await model.loadOlder()
        XCTAssertTrue(threadReads.last?.query.contains("before=t-71") == true)
        XCTAssertEqual(model.items.map(\.id), (21...120).map { "t-\($0)" })
        await model.loadOlder()
        XCTAssertEqual(model.items.map(\.id), (1...120).map { "t-\($0)" })
        XCTAssertFalse(model.hasOlderHistory)
    }

    // S5
    func testTheReaderReadsOnePageAndThenThePageBefore() async throws {
        let model = sessionModel()
        let first = await model.thread("th-1")
        let newest = try XCTUnwrap(first)
        XCTAssertEqual(newest.items.count, 50)
        XCTAssertEqual(newest.hasMore, true)
        let second = await model.thread("th-1", before: "t-71")
        let older = try XCTUnwrap(second)
        XCTAssertEqual(older.items.map(\.id), (21...70).map { "t-\($0)" })
    }

    // S5 of #1171: the Mac opens the session the phone shows. The older pages stay and the newest page goes after them.
    func testOpeningTheSessionOnTheMacKeepsTheLoadedOlderPages() async {
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        await model.loadOlder()
        XCTAssertEqual(model.items.map(\.id), (21...120).map { "t-\($0)" })

        var chat = server.chat
        chat.threadID = "th-1"
        chat.items = (1...130).map { RemoteChatItem(id: "t-\($0)", kind: "user", date: Date(), text: "t\($0)") }
        server.chat = chat
        await model.refresh()
        XCTAssertTrue(model.sessionOpen)
        XCTAssertEqual(model.items.map(\.id), (21...130).map { "t-\($0)" }, "the older pages stay and the newest page follows them")
        XCTAssertTrue(model.hasOlderHistory)
    }

    // S6
    func testAMacThatIgnoresTheLimitStillShowsTheThread() async {
        server.threadsIgnoreLimit = true
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        XCTAssertEqual(model.items.count, 120, "the answer is taken as the whole thread")
        XCTAssertFalse(model.hasOlderHistory)
    }

    private var chatReads: [MockIronPetServer.Recorded] {
        server.requests.filter { $0.method == "GET" && ($0.path == "/v1/chat/current" || $0.path.hasPrefix("/v1/chat/threads/")) }
    }

    // S3, S4: the Mac's open chat is the session. Every read names a limit, and a streaming reply in a long thread costs no read.
    func testTheOpenChatReadsOnlyPagesAndAStreamingReplyReadsNothing() async {
        var chat = server.chat
        chat.threadID = "th-1"
        chat.items = (1...2000).map { RemoteChatItem(id: "t-\($0)", kind: "user", date: Date(), text: "t\($0)") }
        server.chat = chat
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { model.sessionOpen && !model.items.isEmpty }
        XCTAssertEqual(model.items.count, 50)
        XCTAssertTrue(model.hasOlderHistory)
        // The event socket opens after the first page shows, and its connect signal reads the session once more. That read is
        // startup, not a streamed chunk, so the count is taken after the socket is open and the reads have stopped.
        await poll { server.openSocketCount > 0 }
        await settle { chatReads.count }
        let before = chatReads.count

        server.streamChunk(item: "reply", "Hello")
        server.streamChunk(item: "reply", " there")
        await poll { model.items.last?.text == "Hello there" }
        XCTAssertEqual(model.items.last?.text, "Hello there")
        XCTAssertEqual(chatReads.count, before, "the text in the event replaces the message with no read")
        XCTAssertTrue(chatReads.allSatisfy { $0.query.contains("limit=") }, "no read asks for the whole thread")
    }

    // S3: a session that is not open, reloaded after a gap, reads a page and never the whole thread.
    func testAReloadOfASavedSessionStillNamesALimit() async {
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        await model.refresh()
        XCTAssertFalse(chatReads.isEmpty)
        XCTAssertTrue(chatReads.allSatisfy { $0.query.contains("limit=") })
        XCTAssertEqual(model.items.count, 50)
    }

    // A change in the Mac's own chat makes the reload read the session again; the older pages the user loaded stay.
    func testAReloadKeepsTheOlderPagesAlreadyLoaded() async {
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        await model.loadOlder()
        XCTAssertEqual(model.items.count, 100)
        var chat = server.chat
        chat.items = [RemoteChatItem(id: "o2", kind: "user", text: "Another message elsewhere")]
        server.chat = chat
        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), (21...120).map { "t-\($0)" })
        XCTAssertTrue(model.hasOlderHistory)
    }

    // S8: find searches what is loaded. The session shows one page, and a page loaded on scroll joins the matches.
    func testFindMatchesOverTheLoadedPagesOfASession() async {
        server.setThreadItems((1...120).map { RemoteChatItem(id: "t-\($0)", kind: "user", date: Date(), text: $0 == 100 ? "needle new" : ($0 == 30 ? "needle old" : "t\($0)")) }, for: "th-1")
        let model = sessionModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        XCTAssertEqual(RemoteChatFind.matches(query: "needle", in: model.displayItems).count, 1, "only the loaded page is searched")
        await model.loadOlder()
        XCTAssertEqual(RemoteChatFind.matches(query: "needle", in: model.displayItems).count, 2, "an older page loaded on scroll is searched too")
    }

    private func longChat(_ thread: String, prefix: String) -> RemoteChatSnapshot {
        var chat = server.chat
        chat.threadID = thread
        chat.items = (1...2000).map { RemoteChatItem(id: "\(prefix)-\($0)", kind: "user", date: Date(), text: "\(prefix)\($0)") }
        return chat
    }

    private func openChatModel() -> ChatModel {
        let client = client()
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ChatModel(client: client, events: events, onUnauthorized: {})
    }

    // S3: the Mac's open chat has 2,000 items. Opening it, the Mac switching to another long thread and back, and a read after an
    // event-bus gap (the Mac relaunched, so the cursor is refused) each read a page, never the whole thread.
    func testSwitchingAwayAndBackAndAnEventBusGapReadWithALimit() async {
        server.chat = longChat("th-a", prefix: "a")
        server.chatCursor = (epoch: "launch-1", seq: 10, changed: [])
        let model = openChatModel()
        model.start()
        defer { model.stop() }
        await poll { !model.items.isEmpty }
        XCTAssertEqual(model.items.count, 50)

        // A switch of the open thread is a change that names no message, so the Mac answers with a page and not a delta.
        server.chat = longChat("th-b", prefix: "b")
        server.chatCursor = (epoch: "launch-1b", seq: 11, changed: [])
        await model.refresh()
        XCTAssertEqual(model.items.last?.id, "b-2000")
        XCTAssertEqual(model.items.count, 50, "the other thread shows its newest page")

        server.chat = longChat("th-a", prefix: "a")
        server.chatCursor = (epoch: "launch-1c", seq: 12, changed: [])
        await model.refresh()
        XCTAssertEqual(model.items.last?.id, "a-2000")

        // The Mac relaunched: the phone's cursor names the old epoch, so the answer is a page and not a delta.
        server.chatCursor = (epoch: "launch-2", seq: 3, changed: [])
        await model.refresh()
        XCTAssertEqual(model.items.last?.id, "a-2000")
        XCTAssertEqual(model.items.count, 50)

        let reads = server.requests.filter { $0.method == "GET" && $0.path == "/v1/chat/current" }
        XCTAssertGreaterThanOrEqual(reads.count, 4)
        XCTAssertTrue(reads.allSatisfy { $0.query.contains("limit=50") }, "every read of the open chat names a limit")
    }
}
