import XCTest
import IronPetKit
@testable import IronPetRemote

/// Find counts the whole chat through the Mac's store, though the phone holds one page, and a jump to an old match loads the messages
/// down to it. A Mac from before the route leaves find on the messages the phone holds.
@MainActor
final class ChatFindWholeThreadTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        var items = (1...120).map { RemoteChatItem(id: "t-\($0)", kind: "user", date: Date(), text: "t\($0)") }
        items[4] = RemoteChatItem(id: "t-5", kind: "user", date: Date(), text: "the needle is here")
        items[119] = RemoteChatItem(id: "t-120", kind: "user", date: Date(), text: "and a needle here")
        server.setThreadItems(items, for: "th-1")
    }

    override func tearDown() { server.stop() }

    private func sessionModel() -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ChatModel(client: client, events: events, session: "th-1", onUnauthorized: {})
    }

    private func poll(_ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func opened() async -> ChatModel {
        let model = sessionModel()
        model.start()
        await poll { !model.items.isEmpty }
        return model
    }

    // S8
    func testTheCountCoversTheWholeThreadThoughOnePageIsLoaded() async throws {
        let model = await opened()
        defer { model.stop() }
        XCTAssertEqual(model.items.count, 50)
        let stored = await model.findInWholeChat("needle")
        let find = ChatFindState()
        find.open()
        find.query = "needle"
        find.setStored(stored, for: "needle")
        find.update(model.displayItems, hasOlder: model.hasOlderHistory)
        XCTAssertEqual(find.matches.map(\.itemID), ["t-5", "t-120"], "the old match counts, and the loaded one once")
        XCTAssertEqual(find.label, "1 of 2")
        XCTAssertEqual(find.current?.itemID, "t-5", "the first match is in a message the phone has not loaded")
        find.step(by: 1)
        XCTAssertEqual(find.current?.itemID, "t-120")
    }

    // S8
    func testJumpingToAnOldMatchLoadsTheMessagesDownToIt() async {
        let model = await opened()
        defer { model.stop() }
        let loaded = await model.loadThrough("t-5")
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.items.first?.id, "t-1", "the match is within ten messages of the start")
        XCTAssertEqual(model.items.last?.id, "t-120")
        XCTAssertEqual(model.items.map(\.id), (1...120).map { "t-\($0)" }, "no gap and no repeat")
        XCTAssertFalse(model.hasOlderHistory)
    }

    // S8
    func testAMacWithoutTheRouteSearchesTheMessagesThePhoneHolds() async {
        server.findUnsupported = true
        let model = await opened()
        defer { model.stop() }
        let stored = await model.findInWholeChat("needle")
        XCTAssertNil(stored)
        let find = ChatFindState()
        find.open()
        find.query = "needle"
        find.setStored(stored, for: "needle")
        find.update(model.displayItems, hasOlder: model.hasOlderHistory)
        XCTAssertEqual(find.matches.map(\.itemID), ["t-120"])
    }

    // S9
    func testAnAnswerForAnotherQueryIsNotUsed() async {
        let model = await opened()
        defer { model.stop() }
        let stored = await model.findInWholeChat("needle")
        let find = ChatFindState()
        find.open()
        find.setStored(stored, for: "needle")
        find.query = "t1"
        find.update(model.displayItems, hasOlder: model.hasOlderHistory)
        XCTAssertTrue(find.matches.allSatisfy { $0.itemID != "t-5" })
    }
}
