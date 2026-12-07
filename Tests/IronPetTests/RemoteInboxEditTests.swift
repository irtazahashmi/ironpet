import XCTest
import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// The two routes the phone's Inbox form uses (#701): an add by the user, and an edit of an open item.
@MainActor
final class RemoteInboxEditTests: XCTestCase {
    func testTheFormsAddAnItemTheUserMadeWithEveryField() async throws {
        let api = APITestSupport.makeAPI()
        let answer = try RemoteTasks(api: api).addByHand(["title": "Book the MOT", "notes": "Winter tyres", "due": "2026-12-24", "labels": ["car", "Car", "home"]])
        let item = try XCTUnwrap(api.tasks.suggestions.first)
        XCTAssertEqual([item.title, item.notes, item.due ?? ""], ["Book the MOT", "Winter tyres", "2026-12-24"])
        XCTAssertEqual(item.labels, ["car", "home"])
        XCTAssertEqual(item.originKind, .user)
        XCTAssertEqual(answer["id"] as? String, item.id)
        XCTAssertEqual(answer["labels"] as? [String], ["car", "home"])
    }

    func testAnEditReplacesTheFieldsAndABlankDueClearsTheDate() async throws {
        let api = APITestSupport.makeAPI()
        let route = RemoteTasks(api: api)
        let id = try XCTUnwrap(try route.addByHand(["title": "Call Anna", "due": "2026-12-07", "labels": ["work"]])["id"] as? String)
        _ = try route.edit(id, ["title": "Call Anna about Oslo", "notes": "before lunch", "due": "", "labels": ["calls"]])
        let item = try XCTUnwrap(api.tasks.suggestions.first { $0.id == id })
        XCTAssertEqual([item.title, item.notes], ["Call Anna about Oslo", "before lunch"])
        XCTAssertNil(item.due)
        XCTAssertEqual(item.labels, ["calls"])
    }

    func testTheRoutesRefuseABlankTitleABadDateAndAnUnknownItem() async throws {
        let route = RemoteTasks(api: APITestSupport.makeAPI())
        XCTAssertThrowsError(try route.addByHand(["title": "  "])) { XCTAssertEqual(($0 as? RemoteFailure ?? RemoteFailure($0)).status, 400) }
        XCTAssertThrowsError(try route.addByHand([:])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try route.addByHand(["title": "x", "due": "next week"])) { XCTAssertEqual(RemoteFailure($0).status, 400) }
        XCTAssertThrowsError(try route.addByHand(["title": "x", "labels": "car"])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try route.edit("nope", ["title": "x"])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 404) }
    }
}
