import XCTest
@testable import IronPetCore

/// A fake `codex app-server`: answers the JSON-RPC requests a test scripts and records everything the app sent.
final class FakeCodexProcess: DesktopCodexProcess, @unchecked Sendable {
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var sentLines: [[String: Any]] = []
    var signedIn = true
    var terminated = false

    init() { (lines, continuation) = AsyncStream<String>.makeStream() }

    var sent: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return sentLines }
    func sent(method: String) -> [[String: Any]] { sent.filter { $0["method"] as? String == method } }

    func send(_ line: String) throws {
        let object = (try JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        lock.lock(); sentLines.append(object); lock.unlock()
        guard let method = object["method"] as? String, let id = object["id"] else { return }
        switch method {
        case "initialize": push(["id": id, "result": [String: Any]()])
        case "account/read": push(["id": id, "result": signedIn ? ["account": ["type": "chatgpt"]] : ["account": NSNull()]])
        case "thread/start": push(["id": id, "result": ["thread": ["id": "th1"]]])
        case "turn/start": push(["id": id, "result": ["turn": ["id": "tu1"]]])
        default: push(["id": id, "result": [String: Any]()])
        }
    }

    func push(_ object: [String: Any]) {
        continuation.yield(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }

    func toolCall(requestID: Int, callID: String, tool: String, arguments: [String: Any]) {
        push(["id": requestID, "method": "item/tool/call", "params": ["threadId": "th1", "turnId": "tu1", "callId": callID, "tool": tool, "arguments": arguments]])
    }

    func terminate() { terminated = true; continuation.finish() }
    func exit() { continuation.finish() }
}

final class FakeCodexLauncher: DesktopCodexLauncher, @unchecked Sendable {
    var installed = true
    var features = "shell_tool stable true\nunified_exec stable true\nplugins stable true\nweb_search_request stable true\nundo stable false\n"
    var mcp = #"[{"name": "github"}, {"name": "my-server_2"}]"#
    var mcpStatus: Int32 = 0
    var ran: [[String]] = []
    var launched: [[String]] = []
    let process: FakeCodexProcess
    init(process: FakeCodexProcess) { self.process = process }

    var workdir: String { "/tmp/ironpet-codex-test" }
    func findCodex() -> String? { installed ? "/usr/local/bin/codex" : nil }
    func run(_ arguments: [String]) async -> (status: Int32, output: String) {
        ran.append(arguments)
        return arguments.contains("mcp") ? (mcpStatus, mcp) : (0, features)
    }
    func launch(arguments: [String]) throws -> DesktopCodexProcess { launched.append(arguments); return process }
}

final class DesktopCodexTests: XCTestCase {
    private func setUp(signedIn: Bool = true) -> (FakeCodexProcess, FakeCodexLauncher, DesktopCodexServer, CodexDesktopProvider) {
        let process = FakeCodexProcess()
        process.signedIn = signedIn
        let launcher = FakeCodexLauncher(process: process)
        let server = DesktopCodexServer(launcher: launcher)
        return (process, launcher, server, CodexDesktopProvider(model: "", server: server))
    }

    private func waitFor(_ condition: @autoclosure () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(condition())
    }

    // MARK: Launch

    func testTheServerStartsWithShellWebPluginsAndMCPServersOff() async throws {
        let (_, launcher, server, _) = setUp()
        try await server.start()
        let args = try XCTUnwrap(launcher.launched.first)
        XCTAssertEqual(args.first, "app-server")
        for feature in ["shell_tool", "unified_exec", "plugins", "web_search_request"] {
            XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "--disable" && $1 == feature }, "\(feature) is disabled")
        }
        XCTAssertFalse(args.contains("undo"), "only features this Codex lists and ironpet disables are passed")
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == #"web_search="disabled""# })
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == "mcp_servers.github.enabled=false" })
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-c" && $1 == "mcp_servers.my-server_2.enabled=false" })
        XCTAssertEqual(launcher.ran.last?.suffix(3).map { $0 }, ["mcp", "list", "--json"])
    }

    func testACodexThatCannotDisableItsShellIsRefused() async {
        let (_, launcher, server, _) = setUp()
        launcher.features = "plugins stable true\n"
        do { try await server.start(); XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("shell tool"))
        }
        XCTAssertTrue(launcher.launched.isEmpty)
    }

    func testAnMCPServerListThatCannotBeReadOrNamedStopsTheLaunch() async {
        let (_, launcher, server, _) = setUp()
        launcher.mcpStatus = 1
        do { try await server.start(); XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("MCP"))
        }
        launcher.mcpStatus = 0
        launcher.mcp = #"[{"name": "bad name; rm"}]"#
        do { try await server.start(); XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("MCP"))
        }
        XCTAssertTrue(launcher.launched.isEmpty)
    }

    // MARK: Signed out

    func testSignedOutCodexSendsNoRequestAndSaysWhatToDo() async {
        let (process, _, _, provider) = setUp(signedIn: false)
        do {
            _ = try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("codex login"), error.localizedDescription)
        }
        XCTAssertTrue(process.sent(method: "thread/start").isEmpty)
        XCTAssertTrue(process.sent(method: "turn/start").isEmpty)
        XCTAssertTrue(process.terminated, "the server it started is stopped")
    }

    // MARK: A request

    func testTheThreadHasOnlyTheDesktopToolsAndIsReadOnly() async throws {
        let (process, _, _, provider) = setUp()
        let provider2 = CodexDesktopProvider(model: "gpt-5.5", server: DesktopCodexServer(launcher: FakeCodexLauncher(process: process)))
        let turn = Task { try await provider2.turn(history: [.user("go")], screen: DesktopScreenBlock(text: "Screen now", picture: DesktopPicture(data: Data([0xFF, 0xD8, 1]), mediaType: "image/jpeg")), system: "SYSTEM", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.push(["method": "turn/completed", "params": ["threadId": "th1", "turn": ["status": "completed"]]])
        _ = try await turn.value
        _ = provider
        let params = try XCTUnwrap(process.sent(method: "thread/start").first?["params"] as? [String: Any])
        let tools = try XCTUnwrap(params["dynamicTools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, DesktopAgentTools.all.map(\.name))
        XCTAssertEqual(params["sandbox"] as? String, "read-only")
        XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        XCTAssertEqual(params["ephemeral"] as? Bool, true)
        XCTAssertEqual(params["model"] as? String, "gpt-5.5")
        XCTAssertEqual((params["config"] as? [String: Any])?["web_search"] as? String, "disabled")
        XCTAssertTrue((params["baseInstructions"] as? String ?? "").hasSuffix("SYSTEM"))
        XCTAssertEqual(params["cwd"] as? String, "/tmp/ironpet-codex-test")
        let input = try XCTUnwrap((process.sent(method: "turn/start").first?["params"] as? [String: Any])?["input"] as? [[String: Any]])
        XCTAssertEqual(input.first?["text"] as? String, "go\n\nScreen now")
        XCTAssertEqual(input.map { $0["type"] as? String }, ["text", "image"], "S136: the first turn carries the request, the screen text and the picture")
        XCTAssertTrue((input[1]["url"] as? String ?? "").hasPrefix("data:image/jpeg;base64,"))
    }

    func testAToolCallRunsAndItsResultAndTheNewScreenAreAnsweredOnTheNextTurn() async throws {
        let (process, _, _, provider) = setUp()
        let ran = LockedBox<[String]>([])
        let first = Task {
            try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { call in ran.append(call.name); return DesktopToolResult(text: "pressed [7]") }
        }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.toolCall(requestID: 90, callID: "call-1", tool: "press", arguments: ["id": 7])
        let turn = try await first.value
        XCTAssertEqual(ran.value, ["press"])
        XCTAssertEqual(turn.calls.map(\.name), ["press"])
        XCTAssertEqual(turn.calls.first?.args["id"] as? Int, 7)
        XCTAssertEqual(turn.calls.first?.id, "call-1")
        XCTAssertTrue(process.sent.filter { $0["id"] as? Int == 90 }.isEmpty, "Codex waits for the result until the next turn")

        let call = try XCTUnwrap(turn.calls.first)
        let second = Task {
            try await provider.turn(history: [.user("go"), .assistant(text: "", calls: [call]),
                                              .results([.init(call: call, outcome: DesktopToolResult(text: "pressed [7]"))], note: "")],
                                    screen: DesktopScreenBlock(text: "New screen:\nFrontmost app: A", picture: DesktopPicture(data: Data([0xFF, 0xD8, 9]), mediaType: "image/jpeg")),
                                    system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "") }
        }
        try await waitFor(!process.sent.filter { $0["id"] as? Int == 90 }.isEmpty)
        let reply = try XCTUnwrap(process.sent.first { $0["id"] as? Int == 90 })
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["success"] as? Bool, true)
        let items = try XCTUnwrap(result["contentItems"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["type"] as? String }, ["inputImage", "inputText"])
        XCTAssertTrue((items[1]["text"] as? String ?? "").contains("pressed [7]\n\nNew screen:\nFrontmost app: A"))
        process.push(["method": "item/agentMessage/delta", "params": ["delta": "All "]])
        process.push(["method": "item/agentMessage/delta", "params": ["delta": "set."]])
        process.push(["method": "turn/completed", "params": ["turn": ["status": "completed"]]])
        let end = try await second.value
        XCTAssertEqual(end.text, "All set.")
        XCTAssertTrue(end.calls.isEmpty)
    }

    func testDoneAnswersFinishedAndEndsTheThread() async throws {
        let (process, _, _, provider) = setUp()
        let turn = Task { try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok", finished: "Done it.") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.toolCall(requestID: 91, callID: "call-d", tool: "done", arguments: ["summary": "Done it."])
        let result = try await turn.value
        XCTAssertEqual(result.calls.map(\.name), ["done"])
        let reply = try XCTUnwrap(process.sent.first { $0["id"] as? Int == 91 })
        let items = try XCTUnwrap((reply["result"] as? [String: Any])?["contentItems"] as? [[String: Any]])
        XCTAssertEqual(items.last?["text"] as? String, "Finished. End your turn now.")
        try await waitFor(!process.sent(method: "turn/interrupt").isEmpty)
    }

    func testOtherToolsAndApprovalsAreRefused() async throws {
        let (process, _, _, provider) = setUp()
        let turn = Task { try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.toolCall(requestID: 92, callID: "x", tool: "shell", arguments: [:])
        process.push(["id": 93, "method": "item/commandExecution/requestApproval", "params": ["threadId": "th1"]])
        try await waitFor(process.sent.contains { $0["id"] as? Int == 93 })
        XCTAssertNotNil(process.sent.first { $0["id"] as? Int == 92 }?["error"], "a tool that is not a desktop tool is an error")
        XCTAssertEqual((process.sent.first { $0["id"] as? Int == 93 }?["result"] as? [String: Any])?["decision"] as? String, "cancel")
        process.push(["method": "turn/completed", "params": ["turn": ["status": "completed"]]])
        _ = try await turn.value
    }

    func testAStepThatIsNotADesktopToolEndsTheRequest() async throws {
        let (process, _, _, provider) = setUp()
        let turn = Task { try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.push(["method": "item/started", "params": ["item": ["type": "commandExecution"]]])
        do { _ = try await turn.value; XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("commandExecution"))
        }
    }

    func testAFailedTurnAndAnExitingCLIAreErrors() async throws {
        let (process, _, _, provider) = setUp()
        let failing = Task { try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        process.push(["method": "error", "params": ["willRetry": true, "error": ["message": "again"]]])
        process.push(["method": "error", "params": ["willRetry": false, "error": ["message": "rate limited"]]])
        do { _ = try await failing.value; XCTFail("expected an error") } catch {
            XCTAssertEqual(error.localizedDescription, "Codex: rate limited")
        }
        let (second, _, _, other) = setUp()
        let exiting = Task { try await other.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!second.sent(method: "turn/start").isEmpty)
        second.exit()
        do { _ = try await exiting.value; XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("stopped"))
        }
    }

    func testStoppingInterruptsTheTurn() async throws {
        let (process, _, _, provider) = setUp()
        let turn = Task { try await provider.turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { _ in DesktopToolResult(text: "ok") } }
        try await waitFor(!process.sent(method: "turn/start").isEmpty)
        turn.cancel()
        do { _ = try await turn.value; XCTFail("expected a cancellation") } catch is CancellationError {}
        try await waitFor(!process.sent(method: "turn/interrupt").isEmpty)
    }

    func testTheLoopGetsMoreTurnsThanItsOwnLimitBecauseEachCallIsATurn() {
        XCTAssertEqual(CodexDesktopProvider(model: "", server: DesktopCodexServer(launcher: FakeCodexLauncher(process: FakeCodexProcess()))).turnLimit, 200)
        XCTAssertNil(OpenAIDesktopProvider(key: { nil }, transport: FakeTransport()).turnLimit)
    }
}
