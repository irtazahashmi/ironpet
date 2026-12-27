import XCTest
@testable import IronPetCore

@MainActor
final class ChatItemIndexTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        TestMemory.isolate()
    }

    private func session(items count: Int) -> ChatSession {
        let session = ChatSession(restore: false)
        session.items = (0..<count).map { ChatSession.Item(kind: $0 % 2 == 0 ? .user("question \($0)") : .assistant("reply \($0)")) }
        return session
    }

    func testItemFindsEveryHeldItemByIdAfterEachKindOfChange() async {
        let session = session(items: 50)
        let first = session.items[0], middle = session.items[25]
        XCTAssertEqual(session.item(first.id)?.id, first.id)
        XCTAssertEqual(session.item(middle.id)?.id, middle.id)

        // A removal moves every later item, so the lookup must not keep the old positions.
        session.items.remove(at: 10)
        XCTAssertEqual(session.item(middle.id)?.id, middle.id)
        XCTAssertEqual(session.items.firstIndex { $0.id == middle.id }, 24)

        // An insert in front does the same.
        let inserted = ChatSession.Item(kind: .user("new first"))
        session.items.insert(inserted, at: 0)
        XCTAssertEqual(session.item(inserted.id)?.id, inserted.id)
        XCTAssertEqual(session.item(middle.id)?.id, middle.id)

        // An item that is not held, and no saved thread: nil.
        XCTAssertNil(session.item(UUID()))
    }

    func testItemSeesTheTextOfAnEditedItem() async {
        let session = session(items: 10)
        let id = session.items[3].id
        XCTAssertNotNil(session.item(id))
        session.items[3].kind = .assistant("edited")
        guard case .assistant(let text)? = session.item(id)?.kind else { return XCTFail("item 3 is missing") }
        XCTAssertEqual(text, "edited")
    }

    func testAStreamedReplyKeepsItsRowFindableAndGrowsOneItem() async {
        let session = session(items: 100)
        for i in 0..<200 { session.handleBackground(.assistant("tok\(i) ")) }
        XCTAssertEqual(session.items.count, 101, "the first chunk opens one reply and the rest extend it")
        let reply = session.items[100]
        guard case .assistant(let text) = reply.kind else { return XCTFail("the last item is not a reply") }
        XCTAssertTrue(text.hasPrefix("tok0 tok1 ") && text.hasSuffix("tok199 "))
        guard case .assistant(let found)? = session.item(reply.id)?.kind else { return XCTFail("the reply is not found by id") }
        XCTAssertEqual(found, text)
    }

    func testAMessageThatArrivesDuringAStreamHoldsEveryItemOnceInOrder() async {
        let session = session(items: 10)
        for i in 0..<5 { session.handleBackground(.assistant("a\(i) ")) }
        let user = ChatSession.Item(kind: .user("while streaming"))
        session.items.append(user)
        for i in 0..<5 { session.handleBackground(.assistant("b\(i) ")) }
        let synced = ChatSession.Item(kind: .assistant("synced"))
        session.items.insert(synced, at: 5)

        XCTAssertEqual(Set(session.items.map(\.id)).count, session.items.count, "no item twice")
        XCTAssertEqual(session.items.count, 14)
        let tail = session.items.suffix(3).map { item -> String in
            switch item.kind {
            case .user(let t), .assistant(let t): return t
            default: return "?"
            }
        }
        XCTAssertEqual(tail, ["a0 a1 a2 a3 a4 ", "while streaming", "b0 b1 b2 b3 b4 "])
        XCTAssertEqual(session.items[5].id, synced.id)
        XCTAssertEqual(session.item(user.id)?.id, user.id)
        XCTAssertEqual(session.item(synced.id)?.id, synced.id)
    }

    func testLookingUpEveryItemOfALongThreadDoesNotScanTheThreadPerCall() async {
        let session = session(items: 20_000)
        let ids = session.items.map(\.id)
        let start = Date()
        for id in ids { XCTAssertNotNil(session.item(id)) }
        // A scan per call is 200 million comparisons, tens of seconds in a debug build. The index takes under a second.
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0)
    }

    func testAThreadThatOpensPublishesOneEventWithoutAnId() async {
        let bus = APIEventBus()
        let session = ChatSession(restore: false)
        session.events = bus
        let before = bus.lastSeq
        session.items = (0..<3000).map { ChatSession.Item(kind: .assistant("reply \($0)")) }
        XCTAssertEqual(bus.lastSeq - before, 1, "one event for the whole thread, not one for each item")
        XCTAssertNil(ChatSession.changedItems(old: [], new: session.items))
    }

    func testAFewAddedItemsStillPublishTheirIds() async {
        let old = (0..<20).map { ChatSession.Item(kind: .assistant("reply \($0)")) }
        let added = (0..<3).map { ChatSession.Item(kind: .user("new \($0)")) }
        XCTAssertEqual(ChatSession.changedItems(old: old, new: old + added), added.map(\.id))
    }

    func testOpeningAThreadSetsTheItemArrayOnceAndPublishesOneEvent() async {
        let bus = APIEventBus()
        let session = ChatSession(restore: false)
        session.events = bus
        var signals = 0
        let token = session.changes.observe { signals += 1 }
        let thread = (0..<3000).map { ChatSession.Item(kind: .assistant("reply \($0)")) }
        let events = bus.lastSeq
        session.items = thread
        // Each assignment of `items` copies the array once for the old-array snapshot and runs the comparison once. The open
        // makes one assignment, so it sends one signal and one event, whatever the thread length.
        XCTAssertEqual(signals, 1)
        XCTAssertEqual(bus.lastSeq - events, 1)
        // The snapshot does not stay behind: the next last-item edit takes the path that keeps none.
        session.handleBackground(.assistant("more"))
        withExtendedLifetime(token) {}
        XCTAssertEqual(session.items.count, 3001)
    }
}
