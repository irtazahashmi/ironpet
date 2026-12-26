import XCTest
import IronPetKit
@testable import IronPetCore

/// The chat widget profile of the dashboards engine: what a widget can draw, what it can never reach, and how an error reads.
final class ChatWidgetRuntimeTests: XCTestCase {
    private let totals = "export default { view(ctx) { return Column([Stat({label: 'Total', value: String(ctx.data.total)})]); } }"

    private func render(_ script: String, data: [String: ChatWidgetValue] = [:], state: [String: ChatWidgetValue] = [:]) async throws -> DashboardNode {
        try await ChatWidgetRuntime.render(script: script, data: data, state: state)
    }

    private func failure(_ script: String, data: [String: ChatWidgetValue] = [:]) async -> String {
        do {
            _ = try await render(script, data: data)
            XCTFail("the widget rendered")
            return ""
        } catch {
            return (error as? ChatWidgetRuntime.Failure)?.message ?? "\(error)"
        }
    }

    private func nodes(_ node: DashboardNode) -> [DashboardNode] { [node] + (node.children ?? []).flatMap(nodes) }

    // S1
    func testAViewDrawsFromTheData() async throws {
        let tree = try await render(totals, data: ["total": .number(3)])
        XCTAssertEqual(tree.type, "column")
        XCTAssertEqual(tree.children?.first?.type, "stat")
        XCTAssertEqual(tree.children?.first?.value, "3")
    }

    func testStateIsLaidOverTheDataAndNullHidesAKey() async throws {
        let over = try await render(totals, data: ["total": .number(3)], state: ["total": .number(9)])
        XCTAssertEqual(over.children?.first?.value, "9")
        let hidden = try await render("export default { view(ctx) { return Column([Text(String('total' in ctx.data))]); } }",
                                      data: ["total": .number(3)], state: ["total": .null])
        XCTAssertEqual(hidden.children?.first?.text, "false")
    }

    // S2
    func testASyntaxErrorNamesItsLine() async {
        let message = await failure("export default {\n  view(ctx) {\n    return Column([;\n  }\n}")
        XCTAssertTrue(message.hasPrefix("line 3:"), message)
        XCTAssertGreaterThan(message.count, "line 3:".count + 3, message)
    }

    func testAThrowInTheViewNamesItsLine() async {
        let message = await failure("export default {\n  view(ctx) {\n    const a = 1;\n    const b = 2;\n    throw new Error('no rows');\n  }\n}")
        XCTAssertTrue(message.hasPrefix("line 5:"), message)
        XCTAssertTrue(message.contains("no rows"), message)
    }

    func testAnExportThatIsNotAViewSaysSo() async {
        let message = await failure("export default 5")
        XCTAssertTrue(message.contains("default export"), message)
    }

    func testLineMessageKeepsTheReasonAndDropsTheStack() {
        XCTAssertEqual(DashboardRuntime.lineMessage("Error: boom\n    at view (main.js:7)\n    at __draw (prelude.js:3)"), "line 7: boom")
        XCTAssertEqual(DashboardRuntime.lineMessage("Error: only the prelude\n    at x (prelude.js:3)"), "only the prelude")
    }

    // S3
    func testRunIsRefused() async {
        let message = await failure("export default { view() { ironpet.run('ls'); return Column([]); } }")
        XCTAssertTrue(message.contains("a chat widget cannot run commands"), message)
        XCTAssertTrue(message.hasPrefix("line 1:"), message)
    }

    func testFetchIsRefused() async {
        let message = await failure("export default { view() { ironpet.fetch('https://example.com'); return Column([]); } }")
        XCTAssertTrue(message.contains("a chat widget cannot use the network"), message)
    }

    func testEveryReadAndWriteIsRefused() async {
        for call in ["ironpet.inbox()", "ironpet.alerts()", "ironpet.agents()", "ironpet.notifications()", "ironpet.journal()", "ironpet.time()",
                     "ironpet.automations()", "ironpet.meetings()", "ironpet.memorySearch('a')", "ironpet.screenSearch('a')",
                     "ironpet.inboxDone('a')", "ironpet.inboxRemove('a')", "ironpet.inboxAdd({title: 'a'})", "ironpet.inboxEdit('a', {title: 'b'})",
                     "ironpet.alertDismiss('a')", "ironpet.notificationRead('a')", "ironpet.agentFocus('a')", "ironpet.agentAcknowledge('a')"] {
            let message = await failure("export default { view() { \(call); return Column([]); } }")
            XCTAssertTrue(message.contains("a chat widget cannot read or change IronPet data"), "\(call): \(message)")
        }
    }

    func testTerminalWebSheetAndSecureFieldAreRefused() async {
        for call in ["Terminal({command: ['ls']})", "Web({html: '<b>x</b>'})", "Sheet({open: true, children: []})", "SecureField({onSubmit: () => {}})"] {
            let message = await failure("export default { view() { return Column([\(call)]); } }")
            XCTAssertTrue(message.contains("is not available in a chat widget"), "\(call): \(message)")
        }
    }

    func testOpeningFilesTheChatAndTimersAreRefused() async {
        for (call, text) in [("ironpet.openFile('/tmp/a')", "cannot open files"), ("ironpet.openChat()", "cannot open the chat"),
                             ("ironpet.confirm('sure?')", "cannot ask for a confirmation"), ("__cx.timer.every(1000, () => {})", "cannot use timers")] {
            let message = await failure("export default { view() { \(call); return Column([]); } }")
            XCTAssertTrue(message.contains(text), "\(call): \(message)")
        }
    }

    func testAnImageKeepsItsSymbolAndNeverAnAddressOrAFile() async throws {
        let tree = try await render("export default { view() { return Column([Image({symbol: 'star', url: 'https://example.com/a.png'}), Image({path: 'a.png', alt: 'a'})]); } }")
        let images = nodes(tree).filter { $0.type == "image" }
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(images.first?.symbol, "star")
        XCTAssertTrue(images.allSatisfy { $0.url == nil && $0.path == nil })
    }

    func testAClassThatExtendsDashboardIsRefused() async {
        let message = await failure("export default class extends Dashboard { render() { return Column([]); } }")
        XCTAssertTrue(message.contains("a chat widget cannot be a class that extends Dashboard"), message)
        XCTAssertNotNil(ChatWidgetRuntime.check("export default class extends Dashboard { render() { return Column([]); } }"))
        XCTAssertNil(ChatWidgetRuntime.check(totals))
    }

    func testTheDashboardProfileIsNotChanged() async throws {
        let rendered = try await DashboardRuntime.render(script: "export default { view() { return Column([Web({html: 'x'})]); } }", data: [:], allowed: [], host: DashboardRuntime.Host())
        XCTAssertEqual(rendered.root.children?.first?.type, "web")
    }

    func testTheSanitizerDropsWhatReachesOutside() throws {
        let tree = DashboardNode(type: "column", children: [
            DashboardNode(type: "terminal", command: ["ls"], approved: true), DashboardNode(type: "web", html: "<b>"),
            DashboardNode(type: "sheet", children: [DashboardNode(type: "text", text: "inside")]), DashboardNode(type: "securefield"),
            DashboardNode(type: "image", url: "https://example.com/a.png", path: "a.png"),
            DashboardNode(type: "card", children: [DashboardNode(type: "terminal"), DashboardNode(type: "text", text: "kept")]),
        ])
        let clean = try ChatWidgetRuntime.sanitized(tree)
        XCTAssertEqual(clean.children?.map(\.type), ["image", "card"])
        XCTAssertNil(clean.children?.first?.url)
        XCTAssertNil(clean.children?.first?.path)
        XCTAssertEqual(clean.children?.last?.children?.map(\.type), ["text"])
    }

    // S11
    func testLimitsRefuseWithAReasonTheAgentCanActOn() async throws {
        XCTAssertEqual(ChatWidgetRuntime.problem(script: String(repeating: "a", count: 33 * 1024), data: [:]), "the script is longer than 32 KiB")
        XCTAssertEqual(ChatWidgetRuntime.problem(script: totals, data: ["x": .string(String(repeating: "a", count: 33 * 1024))]), "data is larger than 32 KiB")
        XCTAssertNil(ChatWidgetRuntime.problem(script: totals, data: ["x": .number(1)]))

        let tooMany = await failure("export default { view() { return Column(Array.from({length: 401}, (_, i) => Text('row ' + i))); } }")
        XCTAssertTrue(tooMany.contains("more than 400 components"), tooMany)

        let deep = await failure("export default { view() { let n = Text('x'); for (let i = 0; i < 20; i++) n = Column([n]); return n; } }")
        XCTAssertTrue(deep.contains("deeper than 16 levels"), deep)

        let large = await failure("export default { view() { return Column([Text('a'.repeat(70000))]); } }")
        XCTAssertTrue(large.contains("64 KiB"), large)

        let slow = await failure("export default { view() { while (true) {} } }")
        XCTAssertTrue(slow.contains("ran too long"), slow)
    }

    func testAClickThatGrowsTheStateTooMuchIsRefused() async throws {
        let script = "export default { view(ctx) { return Column([Button({label: 'Grow', onClick: () => ironpet.setData({big: 'x'.repeat(17 * 1024)})})]); } }"
        let tree = try await render(script)
        let handler = try XCTUnwrap(tree.children?.first?.action)
        do {
            _ = try await ChatWidgetRuntime.click(script: script, data: [:], state: [:], handler: handler, value: nil)
            XCTFail("the click ran")
        } catch {
            XCTAssertTrue(((error as? ChatWidgetRuntime.Failure)?.message ?? "").contains("16 KiB"), "\(error)")
        }
    }

    // S4, at the runtime
    func testAToggleClickSetsStateAndDrawsAgain() async throws {
        let script = """
        export default { view(ctx) {
          const rows = ctx.data.sorted ? ['a', 'b'] : ['b', 'a'];
          return Column([Toggle({label: 'Sort', value: ctx.data.sorted, onChange: v => ironpet.setData({sorted: v})}), List(rows.map(r => ({title: r})))]);
        } }
        """
        let first = try await render(script, data: ["sorted": .bool(false)])
        let toggle = try XCTUnwrap(first.children?.first)
        XCTAssertEqual(first.children?.last?.children?.map(\.text), ["b", "a"])
        let clicked = try await ChatWidgetRuntime.click(script: script, data: ["sorted": .bool(false)], state: [:], handler: try XCTUnwrap(toggle.action), value: "true")
        XCTAssertEqual(clicked.state, ["sorted": .bool(true)])
        XCTAssertEqual(clicked.tree.children?.last?.children?.map(\.text), ["a", "b"])
    }

    func testAPromptAndALinkComeBackAsEffects() async throws {
        let script = "export default { view() { return Column([Button({label: 'Ask', onClick: () => ironpet.prompt('Show me the cheapest one')}), Button({label: 'Go', onClick: () => ironpet.open('https://example.com/a')})]); } }"
        let tree = try await render(script)
        let ask = try XCTUnwrap(tree.children?[0].action), go = try XCTUnwrap(tree.children?[1].action)
        let prompt = try await ChatWidgetRuntime.click(script: script, data: [:], state: [:], handler: ask, value: nil)
        XCTAssertEqual(prompt.effects, [DashboardRuntime.Effect(kind: "prompt", value: "Show me the cheapest one")])
        let link = try await ChatWidgetRuntime.click(script: script, data: [:], state: [:], handler: go, value: nil)
        XCTAssertEqual(link.effects, [DashboardRuntime.Effect(kind: "open", value: "https://example.com/a")])
    }

    func testAHandlerThatCallsARefusedFunctionFailsTheClick() async throws {
        let script = "export default { view() { return Column([Button({label: 'Run', onClick: () => ironpet.run('ls')})]); } }"
        let tree = try await render(script)
        do {
            _ = try await ChatWidgetRuntime.click(script: script, data: [:], state: [:], handler: try XCTUnwrap(tree.children?.first?.action), value: nil)
            XCTFail("the click ran")
        } catch {
            XCTAssertTrue(((error as? ChatWidgetRuntime.Failure)?.message ?? "").contains("a chat widget cannot run commands"), "\(error)")
        }
    }
}
