import XCTest
@testable import IronPetCore

/// `chat_widget_show` is the user's chat tool: listed and callable only for the chat, and only while a turn answers.
@MainActor
final class ChatWidgetMCPTests: XCTestCase {
    private var chat: ChatSession!
    private var api: ChatAPI!
    private var deliver: [(AgentEvent) -> Void] = []
    private var threads: URL!
    private var previousThreads: URL!
    private let script = "export default { view(ctx) { return Column([Stat({label: 'Total', value: String(ctx.data.total)})]); } }"

    override func setUp() async throws {
        try await super.setUp()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-widget-mcp-\(UUID().uuidString)")
        ThreadStore.directory = threads
        chat = ChatSession(restore: false)
        chat.workspace = FileManager.default.temporaryDirectory
        deliver = []
        chat.turnRunner = { [unowned self] _, onEvent in deliver.append(onEvent) }
        api = ChatAPI(session: chat)
    }

    override func tearDown() async throws {
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
        try await super.tearDown()
    }

    private func startTurn() async throws {
        XCTAssertEqual(chat.submitLocal("show", files: [], reply: nil), .sent)
        for _ in 0..<200 where deliver.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        deliver.last?(.session("mcp-thread"))
    }

    private func rpc(_ method: String, _ params: [String: Any] = [:], caller: String? = nil, job: Bool = false, review: Bool = false) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, caller: caller, jobScope: job, reviewScope: review, chat: api)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func names(caller: String? = nil, job: Bool = false, review: Bool = false) async throws -> Set<String> {
        let reply = try await rpc("tools/list", caller: caller, job: job, review: review)
        let tools = try XCTUnwrap((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        return Set(tools.compactMap { $0["name"] as? String })
    }

    private func call(_ arguments: [String: Any]? = nil, caller: String? = nil, job: Bool = false, review: Bool = false) async throws -> (text: String, isError: Bool) {
        let args = arguments ?? ["script": script, "data": ["total": 3], "text": "Total: 3"]
        let reply = try await rpc("tools/call", ["name": "chat_widget_show", "arguments": args], caller: caller, job: job, review: review)
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        return (((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result["isError"] as? Bool ?? false)
    }

    // S9
    func testTheToolIsListedForTheChatOnly() async throws {
        let chatNames = try await names()
        XCTAssertTrue(chatNames.contains("chat_widget_show"))
        XCTAssertTrue(chatNames.contains("chat_threads_list"))
        for hidden in [try await names(caller: "automation:a1"), try await names(caller: "job:j1"), try await names(job: true), try await names(review: true)] {
            XCTAssertFalse(hidden.contains("chat_widget_show"))
        }
        let automation = try await names(caller: "automation:a1")
        XCTAssertTrue(automation.contains("chat_threads_list"), "the other chat tool stays")
    }

    func testACallByNameIsRefusedForEveryOtherCaller() async throws {
        try await startTurn()
        for (label, outcome) in [("automation", try await call(caller: "automation:a1")), ("job caller", try await call(caller: "job:j1")),
                                 ("job scope", try await call(job: true)), ("review scope", try await call(review: true))] {
            XCTAssertTrue(outcome.isError, label)
            XCTAssertFalse(outcome.text.isEmpty, label)
        }
        XCTAssertTrue(chat.items.allSatisfy { $0.widget == nil }, "nothing was added")
        let jobText = try await call(job: true).text
        XCTAssertTrue(jobText.contains("works only while you answer in the chat"), jobText)
    }

    func testNoRunningTurnRefusesTheCall() async throws {
        let outcome = try await call()
        XCTAssertTrue(outcome.isError)
        XCTAssertEqual(outcome.text, "chat_widget_show works only while you answer in the chat")
    }

    func testTheChatCallAddsTheWidgetAndAnswersWithItsID() async throws {
        try await startTurn()
        let outcome = try await call()
        XCTAssertFalse(outcome.isError, outcome.text)
        let item = try XCTUnwrap(chat.items.last { $0.widget != nil })
        XCTAssertTrue(outcome.text.contains(item.id.uuidString), outcome.text)
        XCTAssertEqual(item.kind, .assistant("Total: 3"))
    }

    func testAScriptErrorIsAToolErrorWithTheLine() async throws {
        try await startTurn()
        let outcome = try await call(["script": "export default {\n view() {\n throw new Error('nope');\n }\n}", "text": "x"])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.hasPrefix("line 3:"), outcome.text)
    }

    func testTheToolsDescriptionNamesItsArguments() {
        let tool = ChatMCP.tools.first { $0["name"] as? String == "chat_widget_show" }
        let schema = tool?["inputSchema"] as? [String: Any]
        XCTAssertEqual((schema?["properties"] as? [String: Any]).map { Set($0.keys) }, ["script", "data", "text", "title"])
        XCTAssertEqual(schema?["required"] as? [String], ["script", "text"])
    }

    // S2
    func testTheInstructionsNameBothTools() async throws {
        let reply = try await rpc("initialize")
        let instructions = try XCTUnwrap((reply["result"] as? [String: Any])?["instructions"] as? String)
        XCTAssertEqual(instructions.components(separatedBy: "chat_widget_show").count - 1, 1)
        XCTAssertTrue(instructions.contains("chat_widget_guide"))
        let reply2 = try await rpc("tools/list")
        let tools = try XCTUnwrap((reply2["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let show = try XCTUnwrap(tools.first { $0["name"] as? String == "chat_widget_show" })
        let description = try XCTUnwrap(show["description"] as? String)
        XCTAssertLessThan(description.count, 1200)
        XCTAssertTrue(description.contains("chat_widget_guide"))
    }

    // S3
    private func guideCall(caller: String? = nil, job: Bool = false, review: Bool = false) async throws -> (text: String, isError: Bool) {
        let reply = try await rpc("tools/call", ["name": "chat_widget_guide", "arguments": [String: Any]()], caller: caller, job: job, review: review)
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        return (((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result["isError"] as? Bool ?? false)
    }

    func testTheGuideIsReturnedToTheChatAndHiddenAndRefusedForTheRest() async throws {
        let outcome = try await guideCall()
        XCTAssertFalse(outcome.isError)
        XCTAssertEqual(outcome.text, ChatWidgetCatalogue.guide)
        XCTAssertLessThan(outcome.text.count, 7000)
        let chatNames = try await names()
        XCTAssertTrue(chatNames.contains("chat_widget_guide"))
        for hidden in [try await names(caller: "automation:a1"), try await names(caller: "job:j1"), try await names(job: true), try await names(review: true)] {
            XCTAssertFalse(hidden.contains("chat_widget_guide"))
        }
        for (label, refused) in [("automation", try await guideCall(caller: "automation:a1")), ("job caller", try await guideCall(caller: "job:j1")),
                                 ("job scope", try await guideCall(job: true)), ("review scope", try await guideCall(review: true))] {
            XCTAssertTrue(refused.isError, label)
            XCTAssertFalse(refused.text.contains("Components."), label)
        }
    }
}
