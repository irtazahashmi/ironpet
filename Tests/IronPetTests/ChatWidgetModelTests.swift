import XCTest
import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// A click on a widget in the Mac chat: the model sends it through `ChatAPI`, puts the new view on the message and shows what went wrong.
@MainActor
final class ChatWidgetModelTests: XCTestCase {
    private var h: ChatHarness!
    private var turns: [ACPTurn] = []
    private var threads: URL!
    private var previousThreads: URL!
    private let script = """
    export default { view(ctx) {
      return Column([Toggle({label: 'Sort by price', value: ctx.data.sorted, onChange: v => ironpet.setData({sorted: v})}),
                     TextField({value: ctx.data.q || '', onChange: v => ironpet.setData({q: v})}),
                     Button({label: 'Ask', onClick: () => ironpet.prompt('Show me the cheapest one')}),
                     Button({label: 'Open', onClick: () => ironpet.open('https://example.com/a')}),
                     Button({label: 'Mail', onClick: () => ironpet.open('file:///etc/passwd')}),
                     Text(ctx.data.sorted ? 'sorted' : 'unsorted')]);
    } }
    """

    override func setUp() async throws {
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-chat-widget-model-\(UUID().uuidString)")
        ThreadStore.directory = threads
        h = ChatHarness()
        h.session.workspace = FileManager.default.temporaryDirectory
        turns = []
        h.session.turnRunner = { [unowned self] turn, _ in turns.append(turn) }
    }

    override func tearDown() async throws {
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
    }

    private func put(data: [String: ChatWidgetValue] = ["sorted": .bool(false)]) async throws -> UUID {
        let tree = try await ChatWidgetRuntime.render(script: script, data: data, state: [:])
        var item = ChatItem(kind: .assistant("Sorted: no"))
        item.widget = ChatWidget(script: script, data: data, tree: tree, title: "Laptops")
        h.session.items = [ChatItem(kind: .user("compare")), item]
        await h.model.settle()
        return item.id
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.type == "text" ? node.text : nil].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private func handler(_ node: DashboardNode, type: String, label: String? = nil) -> String? {
        if node.type == type, label == nil || node.label == label, let action = node.action { return action }
        for child in node.children ?? [] { if let found = handler(child, type: type, label: label) { return found } }
        return nil
    }

    // S2
    func testFlippingAToggleShowsTheNewViewWithoutATurnOrAMessage() async throws {
        let id = try await put()
        let before = h.model.items.count
        let tree = try XCTUnwrap(h.model.items.last?.widget?.tree)
        XCTAssertEqual(texts(tree), ["unsorted"])
        let toggle = try XCTUnwrap(handler(tree, type: "toggle"))
        await h.model.widgetClick(item: id, handler: toggle, value: "true")
        let widget = try XCTUnwrap(h.model.items.last?.widget)
        XCTAssertEqual(texts(widget.tree), ["sorted"], "the card shows the new tree")
        XCTAssertEqual(widget.revision, 1)
        XCTAssertEqual(h.model.items.count, before, "a state change adds no message")
        XCTAssertTrue(turns.isEmpty, "a state change starts no turn")
        XCTAssertNil(h.model.widgetProblems[id])
        // The chat holds the same widget, so the next click names the right revision.
        XCTAssertEqual(h.session.items.last?.widget?.revision, 1)
    }

    func testTwoClicksInARowEachSeeTheRevisionTheOneBeforeLeft() async throws {
        let id = try await put()
        let tree = try XCTUnwrap(h.model.items.last?.widget?.tree)
        let toggle = try XCTUnwrap(handler(tree, type: "toggle"))
        await h.model.widgetClick(item: id, handler: toggle, value: "true")
        await h.model.widgetClick(item: id, handler: toggle, value: "false")
        XCTAssertEqual(h.model.items.last?.widget?.revision, 2)
        XCTAssertNil(h.model.widgetProblems[id], "the second click was not taken for a stale one")
        XCTAssertEqual(texts(try XCTUnwrap(h.model.items.last?.widget?.tree)), ["unsorted"])
    }

    func testATypedTextGoesToTheHandlerAsTheValue() async throws {
        let id = try await put()
        let tree = try XCTUnwrap(h.model.items.last?.widget?.tree)
        let field = try XCTUnwrap(handler(tree, type: "textfield"))
        await h.model.widgetClick(item: id, handler: field, value: "13 inch")
        XCTAssertEqual(h.session.items.last?.widget?.state["q"], .string("13 inch"))
    }

    // S3
    func testAButtonThatSendsAPromptAddsThePersonsMessageAndStartsATurn() async throws {
        let id = try await put()
        let tree = try XCTUnwrap(h.model.items.last?.widget?.tree)
        let ask = try XCTUnwrap(handler(tree, type: "button", label: "Ask"))
        await h.model.widgetClick(item: id, handler: ask, value: nil)
        await h.model.settle()
        for _ in 0..<200 where turns.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let last = try XCTUnwrap(h.model.items.last { if case .user = $0.kind { return true } else { return false } })
        XCTAssertEqual(last.kind, .user("Show me the cheapest one"))
        XCTAssertNil(last.origin, "it is the Mac's own message")
        XCTAssertEqual(turns.count, 1, "a turn started")
    }

    func testAStaleClickShowsTheProblem() async throws {
        let id = try await put()
        let tree = try XCTUnwrap(h.model.items.last?.widget?.tree)
        let toggle = try XCTUnwrap(handler(tree, type: "toggle"))
        // The chat's widget moves on behind the window's back, as a click from the iPhone does.
        h.session.items[1].widget?.revision = 5
        await h.model.widgetClick(item: id, handler: toggle, value: "true")
        XCTAssertNotNil(h.model.widgetProblems[id])
        XCTAssertEqual(h.model.items.last?.widget?.revision, 5)
    }

    func testAMessageThatHoldsNoWidgetIsLeftAlone() async throws {
        _ = try await put()
        let user = try XCTUnwrap(h.model.items.first?.id)
        await h.model.widgetClick(item: user, handler: "x", value: nil)
        XCTAssertTrue(h.model.widgetProblems.isEmpty)
        XCTAssertTrue(turns.isEmpty)
    }

    func testOnlyAWebAddressOpens() {
        XCTAssertEqual(ChatViewModel.openableLink("https://example.com/a")?.absoluteString, "https://example.com/a")
        XCTAssertNotNil(ChatViewModel.openableLink("http://example.com"))
        for refused in ["file:///etc/passwd", "ssh://host", "x-apple.systempreferences:", "javascript:alert(1)", "https://", "not a link", ""] {
            XCTAssertNil(ChatViewModel.openableLink(refused), refused)
        }
        XCTAssertNil(ChatViewModel.openableLink(nil))
    }
}
