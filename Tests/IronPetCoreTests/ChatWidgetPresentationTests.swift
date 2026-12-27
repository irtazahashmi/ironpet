import IronPetKit
import XCTest
@testable import IronPetCore

/// What a client that draws widgets decides from a chat item: the row, the hidden tool steps, the VoiceOver label, the text that Copy
/// and Read aloud use, and the height of a card that is not laid out yet.
final class ChatWidgetPresentationTests: XCTestCase {
    private func widget(title: String? = "Totals", tree: DashboardNode = DashboardNode(type: "column", children: [DashboardNode(type: "stat", label: "Total", value: "3")])) -> ChatWidget {
        ChatWidget(script: "export default {}", data: [:], tree: tree, title: title)
    }

    private func assistant(_ text: String = "Total: 3", widget: ChatWidget? = nil) -> ChatItem {
        var item = ChatItem(kind: .assistant(text))
        item.widget = widget
        return item
    }

    private func tool(_ name: String?) -> ChatItem {
        var item = ChatItem(kind: .tool("Ran a tool", ok: true))
        item.run = name.map { ToolRun(name: $0) }
        return item
    }

    // S4
    func testAnAssistantMessageWithAWidgetDrawsTheCardAndOneWithoutDrawsTheBubble() {
        XCTAssertEqual(ChatWidgetPresentation.kind(for: assistant(widget: widget())), .widget)
        XCTAssertEqual(ChatWidgetPresentation.kind(for: assistant()), .text)
    }

    func testAWidgetThatFailedToDecodeLeavesTheTextBubble() throws {
        let saved = #"{"id":"6F1D4E3A-0000-4000-8000-000000000001","kind":{"assistant":{"_0":"Total: 3"}},"widget":{"script":5,"tree":"nope"}}"#
        let item = try JSONDecoder().decode(ChatItem.self, from: Data(saved.utf8))
        XCTAssertNil(item.widget)
        XCTAssertEqual(item.kind, .assistant("Total: 3"))
        XCTAssertEqual(ChatWidgetPresentation.kind(for: item), .text)
    }

    func testOnlyAnAssistantMessageDrawsACard() {
        var user = ChatItem(kind: .user("hi"))
        user.widget = widget()
        XCTAssertEqual(ChatWidgetPresentation.kind(for: user), .text)
    }

    // S7
    func testTheWidgetToolStepsAreHiddenWithAndWithoutTheServerPrefix() {
        for name in ["chat_widget_show", "chat_widget_guide", "mcp__ironpet__chat_widget_show", "mcp__ironpet__chat_widget_guide"] {
            XCTAssertTrue(ChatWidgetPresentation.hidesTool(tool(name)), name)
        }
    }

    func testOtherToolStepsStayAndNonToolItemsAreNeverHidden() {
        for name in ["Bash", "mcp__ironpet__chat_threads_list", "mcp__other__chat_widget_show", nil] {
            XCTAssertFalse(ChatWidgetPresentation.hidesTool(tool(name)), name ?? "no name")
        }
        var notATool = assistant()
        notATool.run = ToolRun(name: "chat_widget_show")
        XCTAssertFalse(ChatWidgetPresentation.hidesTool(notATool))
    }

    // S6
    func testTheCardIsLabelledWithTheTitleOrWidget() {
        XCTAssertEqual(ChatWidgetPresentation.accessibilityLabel(widget(title: "Three laptops")), "Three laptops")
        XCTAssertEqual(ChatWidgetPresentation.accessibilityLabel(widget(title: nil)), "Widget")
        XCTAssertEqual(ChatWidgetPresentation.accessibilityLabel(widget(title: "  ")), "Widget")
    }

    func testCopyAndReadAloudUseTheTextVersion() {
        XCTAssertEqual(ChatWidgetPresentation.spokenText(assistant("Cedar 13 is cheapest.", widget: widget())), "Cedar 13 is cheapest.")
        XCTAssertNil(ChatWidgetPresentation.spokenText(tool("Bash")))
    }

    // S5
    func testTheHeightGrowsWithTheContentAndTheTextSize() {
        let small = ChatWidgetPresentation.estimatedHeight(widget(), scale: 1)
        let table = DashboardNode(type: "column", children: [
            DashboardNode(type: "table", columns: ["A", "B"], rows: (0..<10).map { ["\($0)", "x"] }),
            DashboardNode(type: "chart", points: [1, 2, 3], chart: "line"),
        ])
        let big = ChatWidgetPresentation.estimatedHeight(widget(tree: table), scale: 1)
        XCTAssertGreaterThan(small, 40)
        XCTAssertGreaterThan(big, small + 300, "ten table rows and a chart")
        XCTAssertGreaterThan(ChatWidgetPresentation.estimatedHeight(widget(tree: table), scale: 1.3), big)
    }

    func testATitleAddsHeightAndAnEmptyTreeStillHasACard() {
        let empty = DashboardNode(type: "column", children: [])
        XCTAssertGreaterThan(ChatWidgetPresentation.estimatedHeight(widget(title: "T", tree: empty), scale: 1),
                             ChatWidgetPresentation.estimatedHeight(widget(title: nil, tree: empty), scale: 1))
        XCTAssertGreaterThan(ChatWidgetPresentation.estimatedHeight(widget(title: nil, tree: empty), scale: 1), 0)
    }

    func testAnUnknownNodeHasAHeightAndALongTextWraps() {
        let unknown = DashboardNode(type: "column", children: [DashboardNode(type: "future-thing")])
        XCTAssertGreaterThan(ChatWidgetPresentation.height(unknown, scale: 1), 0)
        let short = DashboardNode(type: "text", text: "hi")
        let long = DashboardNode(type: "text", text: String(repeating: "word ", count: 80))
        XCTAssertGreaterThan(ChatWidgetPresentation.height(long, scale: 1), ChatWidgetPresentation.height(short, scale: 1) * 3)
    }
}
