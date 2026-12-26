import XCTest
@testable import IronPetKit

final class RemoteBubbleDecodingTests: XCTestCase {
    func testABubbleDecodesWithAndWithoutAnAgentID() throws {
        let with = try JSONDecoder().decode(RemoteBubble.self, from: Data(#"{"id":"chat","title":"Bunny: done","agent_id":"bunny"}"#.utf8))
        XCTAssertEqual(with.agentID, "bunny")
        let without = try JSONDecoder().decode(RemoteBubble.self, from: Data(#"{"id":"chat","title":"Ghost: done"}"#.utf8))
        XCTAssertNil(without.agentID)
    }

    func testTheAgentIDIsEncodedOnlyWhenSet() throws {
        let set = try JSONEncoder().encode(RemoteBubble(id: "chat", title: "t", agentID: "bunny"))
        XCTAssertTrue(try XCTUnwrap(String(data: set, encoding: .utf8)).contains(#""agent_id":"bunny""#))
        let unset = try JSONEncoder().encode(RemoteBubble(id: "chat", title: "t"))
        XCTAssertFalse(try XCTUnwrap(String(data: unset, encoding: .utf8)).contains("agent_id"))
    }
}
