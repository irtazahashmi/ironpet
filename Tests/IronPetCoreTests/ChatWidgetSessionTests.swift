import XCTest
import IronPetKit
@testable import IronPetCore

/// A widget on a chat message: showing it from a running turn, keeping it, clicking it from any client, and what clients that do not
/// know widgets see. The turn is a stub that hands its event callback to the test.
@MainActor
final class ChatWidgetSessionTests: XCTestCase {
    private var chat: ChatSession!
    private var api: ChatAPI!
    private var turns: [ACPTurn] = []
    private var deliver: [(AgentEvent) -> Void] = []
    private var threads: URL!
    private var previousThreads: URL!
    /// The thread the chat minted when the first message was sent.
    private var thread = "widget-thread"
    private let script = "export default { view(ctx) { return Column([Stat({label: 'Total', value: String(ctx.data.total)})]); } }"
    private let sortScript = """
    export default { view(ctx) {
      const rows = ctx.data.sorted ? ['a', 'b'] : ['b', 'a'];
      return Column([Toggle({label: 'Sort by price', value: ctx.data.sorted, onChange: v => ironpet.setData({sorted: v})}),
                     Button({label: 'Ask', onClick: () => ironpet.prompt('Show me the cheapest one')}),
                     Button({label: 'Open', onClick: () => ironpet.open('https://example.com/a')}),
                     List(rows.map(r => ({title: r})))]);
    } }
    """

    override func setUp() async throws {
        try await super.setUp()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-chat-widget-\(UUID().uuidString)")
        ThreadStore.directory = threads
        chat = ChatSession(restore: false)
        chat.workspace = FileManager.default.temporaryDirectory
        turns = []
        deliver = []
        chat.turnRunner = { [unowned self] turn, onEvent in turns.append(turn); deliver.append(onEvent) }
        api = ChatAPI(session: chat)
    }

    override func tearDown() async throws {
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
        try await super.tearDown()
    }

    /// Starts a turn and waits until the stub has it, with the thread named.
    private func startTurn() async throws {
        XCTAssertEqual(chat.submitLocal("show me totals", files: [], reply: nil), .sent)
        for _ in 0..<200 where deliver.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let send = try XCTUnwrap(deliver.last, "the turn did not start")
        thread = try XCTUnwrap(chat.threadID, "sending a message names the thread")
        send(.session(thread))
    }

    private func finishTurn() { deliver.last?(.finished(error: nil)) }

    private func show(_ script: String? = nil, data: [String: Any] = ["total": 3], text: String = "Total: 3", agent: String? = nil) async -> Result<UUID, ChatWidgetRuntime.Failure> {
        await api.showWidget(agent: agent, script: script ?? self.script, data: data, text: text, title: nil)
    }

    private func widgetItem() throws -> ChatSession.Item { try XCTUnwrap(chat.items.last { $0.widget != nil }) }

    // S1
    func testAWidgetBecomesAnAssistantMessageWithItsTextAndView() async throws {
        try await startTurn()
        let id = try await show().get()
        let item = try widgetItem()
        XCTAssertEqual(item.id, id)
        XCTAssertEqual(item.kind, .assistant("Total: 3"))
        let widget = try XCTUnwrap(item.widget)
        XCTAssertEqual(widget.script, script)
        XCTAssertEqual(widget.data, ["total": .number(3)])
        XCTAssertEqual(widget.state, [:])
        XCTAssertEqual(widget.revision, 0)
        XCTAssertEqual(widget.tree.children?.first?.type, "stat")
        XCTAssertEqual(widget.tree.children?.first?.value, "3")
        // Saved: the thread file has the item with its widget.
        chat.threadSaver.flush(id: thread)
        let saved = try XCTUnwrap(ThreadStore.load(thread)?.items.first { $0.id == id })
        XCTAssertEqual(saved.widget, widget)
    }

    func testTheToolAnswersSuccessWithTheItemID() async throws {
        try await startTurn()
        let result = await ChatMCP.call("chat_widget_show", ["script": script, "data": ["total": 3], "text": "Total: 3"], api: api, agent: nil)
        guard case .success(let value) = result, let object = value as? [String: Any] else { return XCTFail("\(result)") }
        XCTAssertEqual(object["id"] as? String, try widgetItem().id.uuidString)
        XCTAssertEqual(object["shown"] as? Bool, true)
    }

    // S2
    func testAScriptErrorIsRefusedWithItsLineAndAddsNothing() async throws {
        try await startTurn()
        deliver.last?(.assistant("Here you go"))
        let before = chat.items
        let syntax = await ChatMCP.call("chat_widget_show", ["script": "export default {\n view(ctx) {\n return Column([;\n }\n}", "text": "x"], api: api, agent: nil)
        guard case .failure(let a) = syntax else { return XCTFail("\(syntax)") }
        XCTAssertTrue(a.message.hasPrefix("line 3:"), a.message)
        let thrown = await ChatMCP.call("chat_widget_show", ["script": "export default {\n view(ctx) {\n\n\n throw new Error('bad rows');\n }\n}", "text": "x"], api: api, agent: nil)
        guard case .failure(let b) = thrown else { return XCTFail("\(thrown)") }
        XCTAssertTrue(b.message.hasPrefix("line 5:"), b.message)
        XCTAssertTrue(b.message.contains("bad rows"), b.message)
        XCTAssertEqual(chat.items, before, "no item was added and the streamed text is untouched")
        XCTAssertEqual(chat.items.last?.kind, .assistant("Here you go"))
    }

    func testTheTextVersionIsRequired() async throws {
        try await startTurn()
        let result = await show(text: "  ")
        guard case .failure(let failure) = result else { return XCTFail("shown without text") }
        XCTAssertTrue(failure.message.contains("text is required"), failure.message)
    }

    // S9, the chat part
    func testNoRunningTurnRefusesTheCall() async throws {
        let result = await show()
        guard case .failure(let failure) = result else { return XCTFail("shown without a turn") }
        XCTAssertEqual(failure.message, "chat_widget_show works only while you answer in the chat")
        XCTAssertTrue(chat.items.isEmpty)
    }

    // S10
    func testTextAfterAWidgetOpensANewMessage() async throws {
        try await startTurn()
        deliver.last?(.assistant("Here is the total."))
        _ = try await show().get()
        deliver.last?(.assistant("Anything else?"))
        deliver.last?(.assistant(" Ask me."))
        let assistants = chat.items.filter { if case .assistant = $0.kind { true } else { false } }
        XCTAssertEqual(assistants.map(\.kind), [.assistant("Here is the total."), .assistant("Total: 3"), .assistant("Anything else? Ask me.")])
        XCTAssertNotNil(assistants[1].widget)
        XCTAssertNil(assistants[2].widget)
    }

    func testTextAfterASteeredReplyAndAWidgetStillOpensANewMessage() async throws {
        try await startTurn()
        _ = try await show().get()
        deliver.last?(.assistant("After"))
        XCTAssertEqual(try widgetItem().kind, .assistant("Total: 3"))
        XCTAssertEqual(chat.items.last?.kind, .assistant("After"))
    }

    // S11
    func testAFifthWidgetPassesAndASixthInTheTurnIsRefused() async throws {
        try await startTurn()
        for _ in 0..<5 { _ = try await show().get() }
        let sixth = await show()
        guard case .failure(let failure) = sixth else { return XCTFail("a sixth widget was shown") }
        XCTAssertTrue(failure.message.contains("at most 5"), failure.message)
        XCTAssertEqual(chat.items.filter { $0.widget != nil }.count, 5)
        // The next turn starts at zero.
        finishTurn()
        XCTAssertEqual(chat.submitLocal("again", files: [], reply: nil), .sent)
        for _ in 0..<200 where deliver.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        deliver.last?(.session(thread))
        _ = try await show().get()
    }

    func testAnOversizedScriptOrDataIsRefused() async throws {
        try await startTurn()
        let big = String(repeating: "a", count: 33 * 1024)
        let script = await show("export default { view() { return Column([]); } } // " + big)
        guard case .failure(let a) = script else { return XCTFail("shown") }
        XCTAssertTrue(a.message.contains("32 KiB"), a.message)
        let data = await show(data: ["x": big])
        guard case .failure(let b) = data else { return XCTFail("shown") }
        XCTAssertTrue(b.message.contains("32 KiB"), b.message)
    }

    // S4
    func testAClickSetsStateDrawsAgainAndBumpsTheRevision() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let first = try XCTUnwrap(widgetItem().widget)
        let toggle = try XCTUnwrap(first.tree.children?.first?.action)
        XCTAssertEqual(first.tree.children?.last?.children?.map(\.text), ["b", "a"])
        let result = try await api.widgetClick(thread: nil, item: id, handler: toggle, value: "true", revision: 0, origin: nil)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.widget.state, ["sorted": .bool(true)])
        XCTAssertEqual(result.widget.revision, 1)
        XCTAssertEqual(result.widget.tree.children?.last?.children?.map(\.text), ["a", "b"])
        XCTAssertEqual(result.widget.data, ["sorted": .bool(false)], "the original data is unchanged")
        XCTAssertEqual(try widgetItem().widget, result.widget)
        chat.threadSaver.flush(id: thread)
        XCTAssertEqual(ThreadStore.load(thread)?.items.first { $0.id == id }?.widget, result.widget)
    }

    // S5
    func testAClickOnAnOldRevisionRunsNothing() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let toggle = try XCTUnwrap(widgetItem().widget?.tree.children?.first?.action)
        _ = try await api.widgetClick(thread: nil, item: id, handler: toggle, value: "true", revision: 0, origin: nil)
        let stale = try await api.widgetClick(thread: nil, item: id, handler: toggle, value: "false", revision: 0, origin: nil)
        XCTAssertEqual(stale.problem, "the widget changed; try again")
        XCTAssertEqual(stale.widget.state, ["sorted": .bool(true)])
        XCTAssertEqual(stale.widget.revision, 1)
        XCTAssertEqual(try widgetItem().widget?.revision, 1)
    }

    func testAClickOnAMessageWithoutAWidgetIsNotFound() async throws {
        try await startTurn()
        deliver.last?(.assistant("plain"))
        let plain = try XCTUnwrap(chat.items.last)
        do {
            _ = try await api.widgetClick(thread: nil, item: plain.id, handler: "h0", value: nil, revision: 0, origin: nil)
            XCTFail("clicked a plain message")
        } catch { XCTAssertEqual((error as? APIError)?.code, .notFound) }
    }

    func testAHandlerThatFailsLeavesTheWidgetAsItWasWithAReason() async throws {
        try await startTurn()
        let script = "export default { view() { return Column([Button({label: 'Run', onClick: () => ironpet.run('ls')})]); } }"
        let id = try await show(script, data: [:]).get()
        let handler = try XCTUnwrap(widgetItem().widget?.tree.children?.first?.action)
        let before = try widgetItem().widget
        let result = try await api.widgetClick(thread: nil, item: id, handler: handler, value: nil, revision: 0, origin: nil)
        XCTAssertTrue(result.problem?.contains("a chat widget cannot run commands") == true, result.problem ?? "nil")
        XCTAssertEqual(result.widget, before)
        XCTAssertEqual(try widgetItem().widget, before)
    }

    func testAHandlerThatNeverEndsIsStopped() async throws {
        try await startTurn()
        let script = "export default { view() { return Column([Button({label: 'Spin', onClick: () => { while (true) {} }})]); } }"
        let id = try await show(script, data: [:]).get()
        let handler = try XCTUnwrap(widgetItem().widget?.tree.children?.first?.action)
        let result = try await api.widgetClick(thread: nil, item: id, handler: handler, value: nil, revision: 0, origin: nil)
        XCTAssertTrue(result.problem?.contains("ran too long") == true, result.problem ?? "nil")
    }

    // S6
    func testAPromptIsSentInTheThreadAsTheClickersMessageAndQueuesBehindARunningTurn() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let ask = try XCTUnwrap(widgetItem().widget?.tree.children?[1].action)
        let origin = ChatOrigin.ios(device: "phone-1")
        let result = try await api.widgetClick(thread: thread, item: id, handler: ask, value: nil, revision: 0, origin: origin)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.effects, [], "the prompt was sent, not handed back")
        XCTAssertEqual(chat.queue.map(\.text), ["Show me the cheapest one"])
        XCTAssertEqual(chat.queue.first?.origin, origin)
        // After the turn the queued message runs as a turn of its own, from the same origin.
        finishTurn()
        for _ in 0..<200 where turns.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(turns.last?.prompt, "Show me the cheapest one")
        XCTAssertEqual(chat.items.last { if case .user = $0.kind { true } else { false } }?.origin, "ios")
    }

    func testAPromptFromTheMacIsTheMacsOwnMessage() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let ask = try XCTUnwrap(widgetItem().widget?.tree.children?[1].action)
        _ = try await api.widgetClick(thread: nil, item: id, handler: ask, value: nil, revision: 0, origin: nil)
        XCTAssertEqual(chat.queue.map(\.text), ["Show me the cheapest one"])
        XCTAssertNil(chat.queue.first?.origin)
    }

    func testALinkComesBackAsAnOpenEffect() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let open = try XCTUnwrap(widgetItem().widget?.tree.children?[2].action)
        let result = try await api.widgetClick(thread: nil, item: id, handler: open, value: nil, revision: 0, origin: nil)
        XCTAssertEqual(result.effects, [DashboardRuntime.Effect(kind: "open", value: "https://example.com/a")])
        XCTAssertEqual(result.widget.revision, 0, "a click that changed nothing keeps the revision")
        XCTAssertEqual(result.wire.effects, [RemoteDashboardEffect(kind: "open", value: "https://example.com/a")])
    }

    func testAClickWorksOnAnItemOfAThreadThatIsNotOpen() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        finishTurn()
        chat.threadSaver.flush(id: thread)
        chat.newChat()
        XCTAssertNotEqual(chat.threadID, thread)
        let saved = try XCTUnwrap(ThreadStore.load(thread)?.items.first { $0.id == id }?.widget)
        let toggle = try XCTUnwrap(saved.tree.children?.first?.action)
        let result = try await api.widgetClick(thread: thread, item: id, handler: toggle, value: "true", revision: 0, origin: .ios(device: "phone-1"))
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.widget.revision, 1)
        XCTAssertEqual(ThreadStore.load(thread)?.items.first { $0.id == id }?.widget, result.widget)
    }

    // S7
    func testTheWidgetSurvivesAReloadAndNoScriptRunsToShowIt() async throws {
        try await startTurn()
        let id = try await show(sortScript, data: ["sorted": false]).get()
        let toggle = try XCTUnwrap(widgetItem().widget?.tree.children?.first?.action)
        let clicked = try await api.widgetClick(thread: nil, item: id, handler: toggle, value: "true", revision: 0, origin: nil)
        finishTurn()
        chat.threadSaver.flush(id: thread)
        let loaded = try XCTUnwrap(ThreadStore.load(thread))
        let item = try XCTUnwrap(loaded.items.first { $0.id == id })
        XCTAssertEqual(item.widget, clicked.widget)
        XCTAssertEqual(item.widget?.state, ["sorted": .bool(true)])
        XCTAssertEqual(item.widget?.revision, 1)
        // Reopening the thread reads the saved view. Nothing in the open path runs a script, so a script that would fail still shows.
        let runs = ChatWidgetRuntime.runCount
        let reopened = ChatSession(restore: false)
        reopened.workspace = FileManager.default.temporaryDirectory
        reopened.open(loaded)
        XCTAssertEqual(reopened.items.first { $0.id == id }?.widget, clicked.widget)
        XCTAssertNotNil(RemoteChat.json(try XCTUnwrap(reopened.items.first { $0.id == id }))["widget"])
        XCTAssertEqual(ChatWidgetRuntime.runCount, runs, "showing a saved widget starts no script")
    }

    func testAWidgetEncodesAndDecodesWithItsItem() throws {
        let tree = DashboardNode(type: "column", children: [DashboardNode(type: "stat", label: "Total", value: "3")])
        let widget = ChatWidget(script: script, data: ["total": .number(3), "rows": .array([.string("a"), .null, .bool(true)])], state: ["k": .object(["n": .number(1.5)])], tree: tree, title: "Totals", revision: 4)
        let item = ChatSession.Item(kind: .assistant("Total: 3"), widget: widget)
        let back = try JSONDecoder().decode(ChatSession.Item.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(back.widget, widget)
        XCTAssertEqual(back, item)
    }

    // S8
    func testAnItemWithoutAWidgetSavesNoWidgetKey() throws {
        let data = try JSONEncoder().encode(ChatSession.Item(kind: .assistant("plain")))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["widget"])
    }

    func testAnUnreadableWidgetKeepsTheItemAndItsText() throws {
        for bad in ["\"oops\"", "{\"script\":1}", "[1,2]", "null", "{\"script\":\"x\",\"tree\":\"no\"}"] {
            let json = "{\"id\":\"\(UUID().uuidString)\",\"kind\":{\"assistant\":{\"_0\":\"Total: 3\"}},\"widget\":\(bad)}"
            let item = try JSONDecoder().decode(ChatSession.Item.self, from: Data(json.utf8))
            XCTAssertEqual(item.kind, .assistant("Total: 3"), bad)
            XCTAssertNil(item.widget, bad)
        }
    }

    func testAnOlderClientReadsTheItemInTheOldShape() throws {
        let widget = ChatWidget(script: script, data: ["total": .number(3)], tree: DashboardNode(type: "column"))
        let item = ChatSession.Item(kind: .assistant("Total: 3"), widget: widget)
        let json = RemoteChat.json(item)
        // The Mac that has no widget support reads the same keys: kind and text.
        XCTAssertEqual(json["kind"] as? String, "assistant")
        XCTAssertEqual(json["text"] as? String, "Total: 3")
        let data = try JSONSerialization.data(withJSONObject: json)
        struct Old: Decodable { var id: String; var kind: String; var text: String? }
        let old = try JSONDecoder().decode(Old.self, from: data)
        XCTAssertEqual(old.kind, "assistant")
        XCTAssertEqual(old.text, "Total: 3")
        let remote = try WireJSON.makeDecoder().decode(RemoteChatItem.self, from: data)
        XCTAssertEqual(remote.kind, "assistant")
        XCTAssertEqual(remote.text, "Total: 3")
        XCTAssertEqual(remote.row, .assistant("Total: 3"))
        XCTAssertEqual(remote.widget?.revision, 0)
        XCTAssertEqual(remote.widget, widget.wire)
        // No script and no data cross the wire.
        let sent = try XCTUnwrap(json["widget"] as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["tree", "revision"])
        XCTAssertNil(RemoteChat.inlineJSON(item), "the phone reads a widget message itself")
    }

    func testTheTextVersionReachesRelaysAndFind() async throws {
        var answers: [String?] = []
        _ = api.onTurn { _, event in if case .finished(let answer) = event { answers.append(answer) } }
        let origin = ChatOrigin.telegram(chat: 1)
        XCTAssertEqual(api.chatSession.submit("totals?", from: origin), .sent)
        for _ in 0..<200 where deliver.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        thread = try XCTUnwrap(chat.threadID)
        deliver.last?(.session(thread))
        _ = try await show().get()
        finishTurn()
        XCTAssertEqual(answers, ["Total: 3"])
        let matches = ChatFind.matches(query: "Total: 3", in: chat.items)
        XCTAssertFalse(matches.isEmpty)
    }

    func testAMessageThatSpeaksOrCopiesUsesTheTextVersion() async throws {
        try await startTurn()
        _ = try await show().get()
        guard case .assistant(let text) = try widgetItem().kind else { return XCTFail("not an assistant item") }
        XCTAssertEqual(text, "Total: 3")
    }
}
