import XCTest
@testable import IronPetCore

/// A saved thread comes to the phone a page at a time, never whole, as `/v1/chat/current` does.
final class RemoteChatThreadPageTests: XCTestCase {
    private func thread(_ count: Int) -> [ChatItem] {
        (1...count).map { ChatItem(kind: .user("m\($0)")) }
    }

    func testALongThreadGivesOnlyTheNewestPageWithHasMore() throws {
        let items = thread(2000)
        let page = try XCTUnwrap(RemoteChat.tail(of: items, limit: 50, before: nil))
        XCTAssertEqual(page.items.count, 50)
        XCTAssertEqual(page.items.map(\.id), items.suffix(50).map(\.id))
        XCTAssertTrue(page.hasMore)
    }

    func testThePageBeforeAMessageEndsJustAboveIt() throws {
        let items = thread(120)
        let page = try XCTUnwrap(RemoteChat.tail(of: items, limit: 50, before: items[70].id.uuidString))
        XCTAssertEqual(page.items.map(\.id), items[20..<70].map(\.id))
        XCTAssertTrue(page.hasMore)
        let first = try XCTUnwrap(RemoteChat.tail(of: items, limit: 50, before: items[20].id.uuidString))
        XCTAssertEqual(first.items.count, 20)
        XCTAssertFalse(first.hasMore)
    }

    func testAnUnknownBeforeGivesNoPageSoThePhoneMergesNothing() {
        XCTAssertNil(RemoteChat.tail(of: thread(10), limit: 5, before: UUID().uuidString))
    }

    func testWithoutALimitTheDefaultLimitStillBoundsTheAnswer() throws {
        let page = try XCTUnwrap(RemoteChat.tail(of: thread(500), limit: nil, before: nil))
        XCTAssertEqual(page.items.count, RemoteChat.defaultLimit)
        XCTAssertTrue(page.hasMore)
    }

    func testAShortThreadHasNothingOlder() throws {
        let page = try XCTUnwrap(RemoteChat.tail(of: thread(3), limit: 50, before: nil))
        XCTAssertEqual(page.items.count, 3)
        XCTAssertFalse(page.hasMore)
    }

    func testTheLimitQueryIsClampedToOneThroughTwoHundred() {
        XCTAssertNil(RemoteChat.clampLimit(nil))
        XCTAssertNil(RemoteChat.clampLimit("many"))
        XCTAssertEqual(RemoteChat.clampLimit("0"), 1)
        XCTAssertEqual(RemoteChat.clampLimit("-5"), 1)
        XCTAssertEqual(RemoteChat.clampLimit("50"), 50)
        XCTAssertEqual(RemoteChat.clampLimit("201"), 200)
        XCTAssertEqual(RemoteChat.clampLimit("100000"), 200)
    }
}
