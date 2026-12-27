import XCTest
import IronPetKit
@testable import IronPetCore

/// The component catalogue behind `chat_widget_guide` matches the runtime's globals, and the instructions stay short.
final class ChatWidgetCatalogueTests: XCTestCase {
    private func wrapped(_ expression: String) -> String { "export default { view(ctx) { return \(expression); } }" }

    // S4
    func testEveryEntryIsAGlobalOfTheChatWidgetProfileAndItsExampleRenders() async throws {
        XCTAssertEqual(Set(ChatWidgetCatalogue.entries.map(\.name)).count, ChatWidgetCatalogue.entries.count, "names are unique")
        for entry in ChatWidgetCatalogue.entries {
            let kind = try await ChatWidgetRuntime.render(script: wrapped("Column([Text(typeof \(entry.name))])"), data: [:], state: [:])
            XCTAssertEqual(kind.children?.first?.text, "function", "\(entry.name) is not a function in the chat widget profile")
            do {
                let tree = try await ChatWidgetRuntime.render(script: wrapped(entry.example), data: [:], state: [:])
                XCTAssertFalse(tree.type.isEmpty, entry.name)
            } catch {
                XCTFail("the example of \(entry.name) does not render: \(error.localizedDescription)")
            }
        }
    }

    func testEveryComponentOfThePreludeIsInTheCatalogueOrRefused() async throws {
        let prelude = DashboardRuntime.Sandbox.prelude
        let pattern = try NSRegularExpression(pattern: #"globalThis\.([A-Z][A-Za-z]*) = "#)
        let found = Set(pattern.matches(in: prelude, range: NSRange(prelude.startIndex..., in: prelude)).compactMap { match in
            Range(match.range(at: 1), in: prelude).map { String(prelude[$0]) }
        })
        // `Dashboard` is the base class of a dashboard script, not a component.
        let components = found.subtracting(["Dashboard"])
        XCTAssertGreaterThan(components.count, 20, "the scan found the prelude's components")
        let known = Set(ChatWidgetCatalogue.entries.map(\.name)).union(ChatWidgetCatalogue.refused)
        XCTAssertEqual(components.subtracting(known), [], "a component of the prelude has no catalogue entry")
        XCTAssertEqual(known.subtracting(components), [], "a catalogue entry names no component of the prelude")
        // The refused list is what the profile refuses.
        for name in ChatWidgetCatalogue.refused {
            do {
                _ = try await ChatWidgetRuntime.render(script: wrapped("Column([\(name)({})])"), data: [:], state: [:])
                XCTFail("\(name) rendered")
            } catch {}
        }
    }

    // S2
    func testTheRuleAndTheToolDescriptionAreShort() {
        XCTAssertLessThan(ChatWidgetAgent.rule.count, 800)
        XCTAssertLessThan(ChatWidgetAgent.showDetail.count, 1200)
        XCTAssertTrue(ChatWidgetAgent.showDetail.contains("chat_widget_guide"))
        XCTAssertTrue(ChatWidgetAgent.rule.contains("chat_widget_show"))
        XCTAssertTrue(ChatWidgetAgent.rule.contains("chat_widget_guide"))
    }

    // S3
    func testTheGuideHasEverySectionAndIsBelowTheLimit() {
        let guide = ChatWidgetCatalogue.guide
        XCTAssertLessThan(guide.count, 7000)
        for part in ["When to use one", "Script shape", "ctx.data", "ironpet.setData", "ironpet.prompt", "ironpet.open", "Refused", "Limits", "Components"] {
            XCTAssertTrue(guide.contains(part), part)
        }
        for entry in ChatWidgetCatalogue.entries { XCTAssertTrue(guide.contains(entry.signature), entry.name) }
        XCTAssertEqual(guide.components(separatedBy: "\nExample, ").count - 1, 4)
    }
}
