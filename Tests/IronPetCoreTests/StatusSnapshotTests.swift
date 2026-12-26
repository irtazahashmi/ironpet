import XCTest
@testable import IronPetCore

/// `GET /status` builds its automation part when it is requested, not on every pet refresh (#1220).
@MainActor
final class StatusSnapshotTests: XCTestCase {
    private func automations(_ count: Int) -> [[String: Any]] {
        (0..<count).map { ["id": "a\($0)", "name": "Automation \($0)", "recentRuns": [["outcome": "ok"]]] }
    }

    func testAPetRefreshRunsNoAutomationWork() async throws {
        let snapshot = StatusSnapshot()
        var calls = 0
        snapshot.setAutomations { calls += 1; return self.automations(40) }
        let store = SessionStore()
        for _ in 0..<100 { snapshot.update(store: store, mood: .working) }
        XCTAssertEqual(calls, 0)
    }

    func testReadingStatusBuildsTheAutomationsOnceWithTheSameKeys() async throws {
        let snapshot = StatusSnapshot()
        var calls = 0
        snapshot.setAutomations { calls += 1; return self.automations(40) }
        snapshot.update(store: SessionStore(), mood: .needsInput)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.request()) as? [String: Any])
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(Set(object.keys), ["mood", "sessions", "automations"])
        XCTAssertEqual(object["mood"] as? String, "needsInput")
        let list = try XCTUnwrap(object["automations"] as? [[String: Any]])
        XCTAssertEqual(list.count, 40)
        XCTAssertNotNil(list.first?["recentRuns"])
    }

    func testStatusBeforeAnyRefreshAnswersWithEmptyParts() async throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: StatusSnapshot().request()) as? [String: Any])
        XCTAssertEqual((object["sessions"] as? [Any])?.count, 0)
        XCTAssertEqual((object["automations"] as? [Any])?.count, 0)
    }
}
