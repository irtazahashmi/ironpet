import XCTest
@testable import IronPetKit

final class FieldVersionTests: XCTestCase {
    func testAClockThatGoesBackwardsStillOrdersTheSecondVersionAfterTheFirst() {
        var clock = HybridClock(node: "node_a")
        let noon: Int64 = 1_796_400_000_000
        let first = clock.tick(wallMs: noon)
        let second = clock.tick(wallMs: noon - 3_600_000)
        XCTAssertLessThan(first, second)
        XCTAssertEqual(second.wallMs, noon)
        XCTAssertEqual(second.counter, first.counter + 1)
        // The wall clock catching up starts the counter again.
        let third = clock.tick(wallMs: noon + 1)
        XCTAssertLessThan(second, third)
        XCTAssertEqual(third.counter, 0)
    }

    func testTheNodeIDBreaksATieOfTimeAndCounter() {
        let a = FieldVersion(wallMs: 5, counter: 2, node: "node_a")
        let b = FieldVersion(wallMs: 5, counter: 2, node: "node_b")
        XCTAssertLessThan(a, b)
        XCTAssertNotEqual(a, b)
        XCTAssertLessThan(a.description, b.description)
    }

    func testReceiveOrdersAfterTheSeenVersionAndTheLastOne() {
        var clock = HybridClock(node: "node_a")
        let own = clock.tick(wallMs: 1_000)
        let remote = FieldVersion(wallMs: 9_000, counter: 4, node: "node_b")
        let next = clock.receive(remote, wallMs: 2_000)
        XCTAssertLessThan(own, next)
        XCTAssertLessThan(remote, next)
        XCTAssertLessThan(next, clock.tick(wallMs: 2_000))
    }

    func testTheStoredFormSortsLikeTheVersionAndReadsBack() {
        let versions = [
            FieldVersion(wallMs: 999, counter: 12, node: "node_b"),
            FieldVersion(wallMs: 1_000, counter: 0, node: "node_a"),
            FieldVersion(wallMs: 1_000, counter: 2, node: "node_a"),
            FieldVersion(wallMs: 1_000, counter: 10, node: "node_a"),
        ]
        XCTAssertEqual(versions.map(\.description), versions.map(\.description).sorted())
        for version in versions { XCTAssertEqual(FieldVersion(version.description), version) }
        XCTAssertNil(FieldVersion("12.3.node_a"))
    }

    func testAChangeEncodesItsVersionAsText() throws {
        let change = Change(id: Change.id(node: "node_a", sequence: 7), recordType: "inbox_item", recordID: "inbox_0123456789ab", field: "due",
                            op: .set, value: "\"Friday\"", version: FieldVersion(wallMs: 1, counter: 0, node: "node_a"), nodeID: "node_a",
                            agentID: "agent_default")
        let data = try JSONEncoder().encode(change)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"000000000000001.0000000000.node_a\""))
        XCTAssertEqual(try JSONDecoder().decode(Change.self, from: data), change)
        XCTAssertEqual(change.id, "node_a:7")
    }
}
