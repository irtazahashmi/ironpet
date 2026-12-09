import IronPetCore
@testable import IronPetKit
import XCTest
@testable import IronPet

@MainActor
final class InboxViewTests: XCTestCase {
    /// S8: the chat link on the item page carries the thread id, and clicking it asks the window to open that thread.
    func testTheChatLinkOpensTheItemsThread() throws {
        let item = TaskSuggestion(id: "a", title: "Test the flow", origin: .automation(id: "agent:chat", name: "chat agent"),
                                  created: Date(timeIntervalSince1970: 1_800_000_000),
                                  sourceRef: TaskStore.refText(["ref": "chat:thread-7", "reason": "Found by the inbox scan in a chat between the user and Bunny"]),
                                  sources: [InboxSource(kind: .chat, ref: "chat:thread-7", label: "Chat")])
        let text = InboxChatLink.text(item.originLine, time: InboxTime.arrived(item.created))
        let link = try XCTUnwrap(text.runs.compactMap(\.link).first)
        XCTAssertEqual(InboxChatLink.thread(from: link), "thread-7")
        XCTAssertEqual(item.sourceRows.first?.action, .showChat(thread: "thread-7"))
    }

    func testNavigationKeysSeparateOpenAndResolvedItemsThatShareAnId() {
        let open = TaskSuggestion(id: "a", title: "A", origin: .meeting(URL(fileURLWithPath: "/tmp/m")), created: Date())
        let record = ResolvedSuggestion(id: "a", title: "A", reason: "r", resolved: Date(), created: Date())
        XCTAssertNotEqual(InboxView.openKey(open), InboxView.resolvedKey(record))
    }

    /// S5: a search term and a label filter still apply in every grouping mode.
    func testASearchAndALabelFilterApplyInEveryGroupingMode() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func item(_ id: String, _ title: String, due: String? = nil, labels: [String] = []) -> TaskSuggestion {
            TaskSuggestion(id: id, title: title, due: due, origin: .automation(id: "agent:chat", name: "x"), created: now, labels: labels)
        }
        let items = [item("a", "Register the car", labels: ["car"]), item("b", "Wash the car", labels: ["home"]), item("c", "Pay the rent", labels: ["car"])]
        for mode in InboxGroupingMode.allCases {
            // The search reads the title, the notes and the labels, so "CAR" finds all three items.
            let byLabelText = InboxView.groups(items, label: nil, search: "CAR", mode: mode, now: now).flatMap(\.items).map(\.id).sorted()
            XCTAssertEqual(byLabelText, ["a", "b", "c"], "search in \(mode)")
            let byTitle = InboxView.groups(items, label: nil, search: "register", mode: mode, now: now).flatMap(\.items).map(\.id)
            XCTAssertEqual(byTitle, ["a"], "title search in \(mode)")
            let both = InboxView.groups(items, label: "car", search: "rent", mode: mode, now: now).flatMap(\.items).map(\.id)
            XCTAssertEqual(both, ["c"], "label and search in \(mode)")
            XCTAssertTrue(InboxView.groups(items, label: nil, search: "zzz", mode: mode, now: now).isEmpty, "no match in \(mode)")
        }
    }
}
