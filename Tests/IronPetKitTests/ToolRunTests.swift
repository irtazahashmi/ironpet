import XCTest
@testable import IronPetKit

/// Sync step 5a (#711): the fields of a tool row, their wire form and the label the iPhone draws.
final class ToolRunTests: XCTestCase {
    private let run = ToolRun(name: "Bash", askedNode: "node_a", askedAgent: "agent_default", ranNode: "node_b")

    func testTheWireItemRoundTripsTheRun() throws {
        let item = RemoteChatItem(id: "1", kind: "tool", text: "Ran ls", ok: true, run: run)
        let data = try JSONEncoder().encode(item)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"ran_node\":\"node_b\""))
        XCTAssertEqual(try JSONDecoder().decode(RemoteChatItem.self, from: data).run, run)
    }

    /// An older Mac sends no `run`, and a newer Mac may send one this build cannot read. Neither hides the row.
    func testAnItemWithoutOrWithAnUnreadableRunStillDecodes() throws {
        let old = try JSONDecoder().decode(RemoteChatItem.self, from: Data(#"{"id":"1","kind":"tool","text":"Ran ls","ok":true}"#.utf8))
        XCTAssertNil(old.run)
        XCTAssertEqual(old.row, .tool("Ran ls", ok: true))
        let odd = try JSONDecoder().decode(RemoteChatItem.self, from: Data(#"{"id":"1","kind":"tool","text":"Ran ls","run":"later"}"#.utf8))
        XCTAssertNil(odd.run)
        XCTAssertEqual(odd.row, .tool("Ran ls", ok: nil))
    }

    func testAStoredLineSavedBeforeRunsDecodesWithNone() throws {
        let line = try JSONDecoder().decode(StoredChatMessage.self, from: Data(#"{"id":"x","role":"tool","text":"Reading the inbox"}"#.utf8))
        XCTAssertNil(line.run)
        XCTAssertEqual(line.text, "Reading the inbox")
    }

    func testAPhoneLineIsLoggedInTheMacItemShape() throws {
        let json = CachedChatStore.item(StoredChatMessage(id: "t1", role: .tool, text: "Reading", run: run))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(ToolRun(object: object["run"]), run)
        let user = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(CachedChatStore.item(StoredChatMessage(id: "u", role: .user, text: "Hi")).utf8)) as? [String: Any])
        XCTAssertNil(user["run"])
    }

    func testTheLabelNamesADeviceOtherThanTheSessionsOwn() {
        let labels = RanOnLabels(sessionOwner: "node_mac", names: ["node_mac": "MacBook Pro", "node_phone": "iPhone"])
        XCTAssertEqual(labels.label(ToolRun(ranNode: "node_phone")), "Ran on iPhone")
        XCTAssertNil(labels.label(ToolRun(ranNode: "node_mac")))
        XCTAssertNil(labels.label(ToolRun(name: "Bash")))
        XCTAssertNil(labels.label(nil))
        XCTAssertEqual(labels.label(ToolRun(ranNode: "node_other")), "Ran on Another device")
    }
}
