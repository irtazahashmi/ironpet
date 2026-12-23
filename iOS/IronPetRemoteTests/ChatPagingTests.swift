import XCTest
import IronPetKit
@testable import IronPetRemote

/// The chat reads the newest page, then the page before its oldest message on scroll, so a long thread is not read whole.
@MainActor
final class ChatPagingTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        server.chat = RemoteChatSnapshot(items: (1...120).map { RemoteChatItem(id: "m-\($0)", kind: "user", date: Date(), origin: "ios", text: "m\($0)") })
    }

    override func tearDown() { server.stop() }

    private func started() async -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let model = ChatModel(client: client, events: events, onUnauthorized: {})
        model.start()
        await poll { model.snapshot != nil }
        return model
    }

    private func poll(_ timeout: Double = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testTheNewestPageLoadsAndEachScrollLoadsTheOnePageBefore() async {
        let model = await started()
        XCTAssertEqual(model.items.count, 50, "a long thread opens on its newest page")
        XCTAssertEqual(model.items.first?.id, "m-71")
        XCTAssertEqual(model.items.last?.id, "m-120")
        XCTAssertTrue(model.hasOlderHistory)

        await model.loadOlder()
        XCTAssertEqual(model.items.count, 100)
        XCTAssertEqual(model.items.first?.id, "m-21")
        XCTAssertTrue(model.hasOlderHistory)

        await model.loadOlder()
        XCTAssertEqual(model.items.count, 120)
        XCTAssertEqual(model.items.map(\.id), (1...120).map { "m-\($0)" }, "the messages stay in order with no repeats")
        XCTAssertFalse(model.hasOlderHistory)
        model.stop()
    }

    func testAReloadKeepsTheOlderPagesAlreadyLoaded() async {
        let model = await started()
        await model.loadOlder()
        XCTAssertEqual(model.items.count, 100)

        await model.refresh()
        XCTAssertEqual(model.items.count, 100, "a reload reads the newest page and keeps the older messages above it")
        XCTAssertEqual(model.items.first?.id, "m-21")
        XCTAssertEqual(model.items.last?.id, "m-120")
        model.stop()
    }

    /// The chat grew by 180 messages while the phone held pages 21 to 120, so the newest page (251 to 300) shares no message with them.
    private func growTheChat() {
        var chat = server.chat
        chat.items = (1...300).map { RemoteChatItem(id: "m-\($0)", kind: "user", date: Date(), origin: "ios", text: "m\($0)") }
        server.chat = chat
    }

    // S3 of #1171: a refresh whose newest page shares no message with the loaded pages fills in the messages between them.
    func testARefreshThatSharesNoMessageWithTheLoadedPagesKeepsThemAndFillsTheGap() async {
        let model = await started()
        await model.loadOlder()
        XCTAssertEqual(model.items.first?.id, "m-21")
        growTheChat()

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), (21...300).map { "m-\($0)" }, "the loaded pages stay, the gap is filled, and nothing repeats")
        XCTAssertTrue(model.hasOlderHistory, "the pages before the loaded ones are still there to load")
        XCTAssertEqual(model.snapshot?.items.count, 50, "the snapshot is the newest page")
        model.stop()
    }

    // S4 of #1171: a Mac without /v1/chat/around gives the newest page and nothing crashes.
    func testARefreshAgainstAMacWithoutAroundTakesTheNewestPage() async {
        let model = await started()
        await model.loadOlder()
        server.findUnsupported = true
        growTheChat()

        await model.refresh()
        XCTAssertEqual(model.items.map(\.id), (251...300).map { "m-\($0)" })
        XCTAssertTrue(model.hasOlderHistory)
        model.stop()
    }

    // S2: turns the Mac, the phone and an automation made keep the Mac's order when the phone reads the newest page and pages back.
    func testTurnsFromEveryOriginKeepTheMacOrderAcrossPages() async {
        var items: [RemoteChatItem] = []
        let base = Date().addingTimeInterval(-10_000)
        for n in 1...130 {
            let origin = ["ios", nil, "automation"][n % 3]
            let kind = n % 4 == 0 ? "notice" : (n % 4 == 1 ? "assistant" : "user")
            items.append(RemoteChatItem(id: "x-\(n)", kind: kind, date: base.addingTimeInterval(Double(n)), order: Int64(n), origin: origin, text: "t\(n)"))
        }
        server.chat = RemoteChatSnapshot(items: items)
        let model = await started()
        await model.loadOlder()
        await model.loadOlder()
        await model.loadOlder()
        XCTAssertEqual(model.items.map(\.id), items.map(\.id), "same order, none missing, none twice")
        model.stop()
    }

    // S8 (phone): with a cursor from the last answer, a reload sends it and takes only the messages that changed.
    func testAReloadAsksAfterTheCursorAndMergesOnlyWhatChanged() async {
        server.chatCursor = (epoch: "launch-1", seq: 10, changed: [])
        let model = await started()
        XCTAssertEqual(model.items.count, 50)

        var chat = server.chat
        chat.items[119] = RemoteChatItem(id: "m-120", kind: "user", date: Date(), origin: "ios", text: "edited")
        chat.items.append(RemoteChatItem(id: "m-121", kind: "user", date: Date(), origin: "ios", text: "m121"))
        server.chat = chat
        server.chatCursor = (epoch: "launch-1", seq: 12, changed: ["m-120", "m-121"])
        await model.refresh()

        let request = server.requests.last { $0.path == "/v1/chat/current" }
        XCTAssertTrue(request?.query.contains("after=10") ?? false)
        XCTAssertTrue(request?.query.contains("epoch=launch-1") ?? false)
        XCTAssertEqual(model.deltaReads, 1)
        XCTAssertEqual(model.items.count, 51, "the new message is appended and the page stays")
        XCTAssertEqual(model.items.first?.id, "m-71")
        XCTAssertEqual(model.items.last?.id, "m-121")
        XCTAssertEqual(model.items.first { $0.id == "m-120" }?.text, "edited")
        model.stop()
    }
}

/// The order the Mac received messages in is the order the phone shows, whichever event arrives first.
@MainActor
final class ChatOrderTests: XCTestCase {
    private func item(_ id: String, _ kind: String, _ seconds: TimeInterval) -> RemoteChatItem {
        RemoteChatItem(id: id, kind: kind, date: Date(timeIntervalSince1970: 1_000 + seconds), origin: kind == "user" ? "ios" : nil, text: id)
    }

    private func ordered(_ arrivals: [RemoteChatItem]) -> [String] {
        var items: [RemoteChatItem] = []
        for new in arrivals { items.insert(new, at: ChatModel.position(of: new, in: items)) }
        return items.map(\.id)
    }

    func testAReplyThatArrivesBeforeItsQuestionShowsBelowIt() {
        let question = item("q", "user", 10), reply = item("a", "assistant", 11)
        XCTAssertEqual(ordered([reply, question]), ["q", "a"])
        XCTAssertEqual(ordered([question, reply]), ["q", "a"])
    }

    func testAMessageDeliveredDuringAReplyShowsAfterThatReply() {
        let first = item("q1", "user", 0), running = item("a1", "assistant", 1), queued = item("q2", "user", 5), answer = item("a2", "assistant", 6)
        XCTAssertEqual(ordered([first, running, queued, answer]), ["q1", "a1", "q2", "a2"])
        XCTAssertEqual(ordered([answer, queued, running, first]), ["q1", "a1", "q2", "a2"], "any arrival order gives the same list, as after a reopen")
    }

    private func numbered(_ id: String, _ kind: String, order: Int64?, _ seconds: TimeInterval = 10) -> RemoteChatItem {
        RemoteChatItem(id: id, kind: kind, date: Date(timeIntervalSince1970: 1_000 + seconds), order: order, text: id)
    }

    func testTwoMessagesInTheSameSecondOrderByTheirOrder() {
        let question = numbered("q", "user", order: 1), tool = numbered("t", "tool", order: 2), reply = numbered("a", "assistant", order: 3)
        XCTAssertEqual(ordered([reply, tool, question]), ["q", "t", "a"])
        XCTAssertEqual(ordered([tool, reply, question]), ["q", "t", "a"])
    }

    func testAnOlderMessageWithoutAnOrderFallsBackToItsDate() {
        let old = numbered("old", "user", order: nil, 1), newer = numbered("new", "assistant", order: 5, 2)
        XCTAssertEqual(ordered([newer, old]), ["old", "new"])
    }

    func testAMessageWithoutADateGoesAtTheEnd() {
        let plain = RemoteChatItem(id: "x", kind: "notice", text: "x")
        XCTAssertEqual(ordered([item("a", "assistant", 1), plain]), ["a", "x"])
    }
}
