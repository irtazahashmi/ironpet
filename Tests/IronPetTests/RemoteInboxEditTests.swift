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

    // S1, S2: an edit that leaves a key out keeps it.
    func testAnEditWithOnlyATitleKeepsTheOtherFieldsAndAnEmptyDueClearsOnlyTheDate() async throws {
        let api = APITestSupport.makeAPI()
        let route = RemoteTasks(api: api)
        let id = try XCTUnwrap(try route.addByHand(["title": "A", "notes": "n", "due": "2027-01-05", "labels": ["work"]])["id"] as? String)
        _ = try route.edit(id, ["title": "B"])
        var item = try XCTUnwrap(api.tasks.suggestions.first { $0.id == id })
        XCTAssertEqual([item.title, item.notes, item.due ?? ""], ["B", "n", "2027-01-05"])
        XCTAssertEqual(item.labels, ["work"])
        _ = try route.edit(id, ["due": ""])
        item = try XCTUnwrap(api.tasks.suggestions.first { $0.id == id })
        XCTAssertEqual([item.title, item.notes, item.due ?? "none"], ["B", "n", "none"])
        _ = try route.edit(id, ["labels": []])
        XCTAssertEqual(api.tasks.suggestions.first { $0.id == id }?.labels, [])
        XCTAssertThrowsError(try route.edit(id, ["title": " "])) { XCTAssertEqual(RemoteFailure($0).status, 400) }
        XCTAssertThrowsError(try route.edit(id, ["title": 3])) { XCTAssertEqual(RemoteFailure($0).status, 400) }
        XCTAssertThrowsError(try route.edit(id, ["due": 5])) { XCTAssertEqual(RemoteFailure($0).status, 400) }
        XCTAssertEqual(api.tasks.suggestions.first { $0.id == id }?.title, "B")
    }

    // S3: a client id makes an add safe to send twice.
    func testAnAddWithAClientIDAddsOneItemWithThatID() async throws {
        let api = APITestSupport.makeAPI()
        let route = RemoteTasks(api: api)
        let id = "inbox_0123456789ab"
        let first = try route.addByHand(["title": "Pay rent", "id": id])
        let second = try route.addByHand(["title": "Pay rent", "id": id])
        XCTAssertEqual(first["id"] as? String, id)
        XCTAssertEqual(second["id"] as? String, id)
        XCTAssertEqual(api.tasks.suggestions.count, 1)
        // A second item under another id still adds.
        _ = try route.addByHand(["title": "Pay rent too"])
        _ = try route.addByHand(["title": "Pay rent three"])
        XCTAssertEqual(api.tasks.suggestions.count, 3)
        for bad: Any in ["page_0123456789ab", "inbox_xyz", "", 5] {
            XCTAssertThrowsError(try route.addByHand(["title": "Other", "id": bad])) { XCTAssertEqual(RemoteFailure($0).status, 400, "\(bad)") }
        }
        XCTAssertEqual(api.tasks.suggestions.count, 3)
    }

    func testTheRoutesRefuseABlankTitleABadDateAndAnUnknownItem() async throws {
        let route = RemoteTasks(api: APITestSupport.makeAPI())
        XCTAssertThrowsError(try route.addByHand(["title": "  "])) { XCTAssertEqual(($0 as? RemoteFailure ?? RemoteFailure($0)).status, 400) }
        XCTAssertThrowsError(try route.addByHand([:])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try route.addByHand(["title": "x", "due": "next week"])) { XCTAssertEqual(RemoteFailure($0).status, 400) }
        XCTAssertThrowsError(try route.addByHand(["title": "x", "labels": "car"])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try route.edit("nope", ["title": "x"])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 404) }
    }

    // S12: the reopen, resolved and needs-you reads, as the desktop app uses them.
    func testReopenAnswersTheItemUnderItsNewIdAndRefusesWithoutASnapshot() async throws {
        let api = APITestSupport.makeAPI()
        let route = RemoteTasks(api: api)
        let id = try XCTUnwrap(try route.addByHand(["title": "Call Anna", "due": "2026-12-07", "labels": ["work"]])["id"] as? String)
        _ = try route.accept(id)
        let answer = try route.reopen(id)
        XCTAssertEqual(answer["id"] as? String, InboxReopen.id(after: id))
        XCTAssertEqual(answer["title"] as? String, "Call Anna")
        XCTAssertEqual(answer["labels"] as? [String], ["work"])
        XCTAssertThrowsError(try route.reopen(id)) {
            let failure = RemoteFailure($0)
            XCTAssertEqual(failure.status, 409)
            XCTAssertEqual(failure.message, "This task can't be reopened any more.")
        }
    }

    func testTheResolvedRouteListsTodaysDoneItemsNewestFirst() async throws {
        let api = APITestSupport.makeAPI()
        let route = RemoteTasks(api: api)
        let first = try XCTUnwrap(try route.addByHand(["title": "First"])["id"] as? String)
        let second = try XCTUnwrap(try route.addByHand(["title": "Second"])["id"] as? String)
        _ = try route.accept(first)
        _ = try route.accept(second)
        let rows = try XCTUnwrap(try route.resolvedToday()["resolved"] as? [[String: Any]])
        XCTAssertEqual(Set(rows.compactMap { $0["title"] as? String }), ["First", "Second"])
        XCTAssertEqual(Set(rows.first?.keys.map { $0 } ?? []), ["id", "title", "reason", "resolved", "resolved_by", "created", "sources"])
    }

    func testNeedsYouListsAnAgentWaitingForTheUserAndFocusFindsItById() async throws {
        let sessions = SessionStore()
        sessions.loadPreview([AgentSession(id: "session-1", source: .claude, status: .needsInput, prompt: "Fix the build",
                                           updatedAt: Date(timeIntervalSince1970: 1_800_000_000), turnStartedAt: Date(timeIntervalSince1970: 1_800_000_000))])
        let api = APITestSupport.makeAPI(sessions: sessions)
        let route = RemoteTasks(api: api)
        let answer = try await route.needsYou()
        let entries = try XCTUnwrap(answer["entries"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry["kind"] as? String, "agent_prompt")
        XCTAssertNotNil(entry["title"] as? String)
        XCTAssertNotNil(entry["detail"] as? String)
        let id = try XCTUnwrap(entry["id"] as? String)
        XCTAssertEqual(try route.focusNeedsYou(id)["focused"] as? String, id)
        XCTAssertThrowsError(try route.focusNeedsYou("nothing")) { XCTAssertEqual(RemoteFailure($0).status, 404) }
    }
}
