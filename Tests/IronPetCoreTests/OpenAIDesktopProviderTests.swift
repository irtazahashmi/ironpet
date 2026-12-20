import XCTest
@testable import IronPetCore
import IronPetKit

@MainActor
final class OpenAIDesktopProviderTests: XCTestCase {
    private func event(_ type: String, _ fields: [String: Any] = [:]) -> String {
        var payload = fields
        payload["type"] = type
        return "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
    }

    /// The events of one function call, as the API reference lists them.
    private func call(index: Int, id: String, name: String, parts: [String]) -> [String] {
        var lines = [event("response.output_item.added", ["output_index": index, "item": ["type": "function_call", "id": "fc_\(id)", "call_id": id, "name": name, "arguments": ""]])]
        for part in parts { lines.append(event("response.function_call_arguments.delta", ["item_id": "fc_\(id)", "output_index": index, "delta": part])) }
        return lines
    }

    private func finishCall(index: Int, id: String, name: String, arguments: String) -> String {
        event("response.function_call_arguments.done", ["item_id": "fc_\(id)", "output_index": index, "arguments": arguments])
    }

    private func completed(input: Int = 100, cached: Int = 40, output: Int = 7) -> String {
        event("response.completed", ["response": ["status": "completed", "usage": ["input_tokens": input, "input_tokens_details": ["cached_tokens": cached], "output_tokens": output]]])
    }

    private func provider(_ transport: FakeTransport, model: String = OpenAIDesktopProvider.defaultModel, key: String? = "sk-test") -> OpenAIDesktopProvider {
        OpenAIDesktopProvider(model: model, key: { key }, transport: transport)
    }

    private func json(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }

    // MARK: S203, S204: the options

    func testAnthropicOptionsByModel() async {
        XCTAssertEqual(DesktopModelOptions.anthropic(model: "claude-sonnet-5-5"), .init(effort: "low", thinking: nil))
        XCTAssertEqual(DesktopModelOptions.anthropic(model: "claude-haiku-5-5"), .init(effort: "low", thinking: "disabled"))
        XCTAssertEqual(DesktopModelOptions.anthropic(model: "claude-opus-5-5"), .init(effort: "low", thinking: nil))
        XCTAssertEqual(DesktopModelOptions.anthropic(model: "claude-future-9"), .init(effort: "low", thinking: nil))
        XCTAssertEqual(DesktopModelOptions.anthropic(model: "claude-haiku-5-5-preview").thinking, "disabled")
        XCTAssertNil(DesktopModelOptions.anthropic(model: "claude-haiku-50").thinking)
        XCTAssertNil(DesktopModelOptions.anthropic(model: "my-claude-haiku-5").thinking)
    }

    func testAnthropicBodyUsesTheOptions() async throws {
        let transport = FakeTransport()
        let sonnet = try json(AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: transport)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertNil(sonnet["thinking"], "disabled is a 400 on Sonnet 5.5")
        XCTAssertEqual((sonnet["output_config"] as? [String: Any])?["effort"] as? String, "low")
        let haiku = try json(AnthropicDesktopProvider(model: "claude-haiku-5-5", key: { "k" }, transport: transport)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertEqual((haiku["thinking"] as? [String: Any])?["type"] as? String, "disabled")
    }

    func testOpenAIReasoningByModel() async {
        for model in ["gpt-6.1-terra", "gpt-6-luna", "gpt-5-mini", "gpt-5.6-terra", "o3", "o4-mini", "o1"] {
            XCTAssertEqual(DesktopModelOptions.openAI(model: model).reasoningEffort, "low", model)
        }
        for model in ["omni-moderation-latest", "openchat-7b", "gpt-4.1", "gpt-4o"] {
            XCTAssertNil(DesktopModelOptions.openAI(model: model).reasoningEffort, model)
        }
    }

    // MARK: S205: the request

    func testTheRequestIsAResponsesBodyWithNoServerHistory() async throws {
        let body = try provider(FakeTransport()).body(history: [.user("hello")], screen: DesktopScreenBlock(text: "Screen"), system: "be quick", tools: DesktopAgentTools.all)
        let object = try json(body)
        XCTAssertEqual(object["model"] as? String, "gpt-6.1-terra")
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["store"] as? Bool, false)
        XCTAssertEqual(object["instructions"] as? String, "be quick")
        XCTAssertEqual((object["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(object["include"] as? [String], ["reasoning.encrypted_content"])
        XCTAssertNil(object["messages"])
        let tools = try XCTUnwrap(object["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, DesktopAgentTools.all.count)
        XCTAssertEqual(tools.first?["type"] as? String, "function")
        XCTAssertNotNil(tools.first?["name"])
        XCTAssertNotNil(tools.first?["parameters"])
        XCTAssertNil(tools.first?["function"])
        let input = try XCTUnwrap(object["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["role"] as? String }, ["user", "user"], "the screen is its own last message")
    }

    func testAModelWithoutReasoningGetsNoReasoningField() async throws {
        let body = try provider(FakeTransport(), model: "gpt-4.1").body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: [])
        XCTAssertNil(try json(body)["reasoning"])
    }

    func testTheHistoryIsFunctionItemsAndTheScreenIsTheLastUserMessage() async throws {
        let press = DesktopToolCall(id: "c1", name: "press", args: ["id": 4, "b": 1])
        let reasoning = #"{"encrypted_content":"abc","id":"rs_1","summary":[],"type":"reasoning"}"#
        let history: [DesktopMessage] = [
            .user("go"), .assistant(text: "Pressing.", calls: [press], opaque: [reasoning]),
            .results([.init(call: press, outcome: DesktopToolResult(text: "pressed [4]"))], note: "the user said stop"),
        ]
        let screen = DesktopScreenBlock(text: "New screen:\nFrontmost app: A", picture: DesktopPicture(data: Data([1, 2]), mediaType: "image/jpeg"))
        let body = try provider(FakeTransport()).body(history: history, screen: screen, system: "sys", tools: [])
        let input = try XCTUnwrap(try json(body)["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { ($0["type"] as? String) ?? ($0["role"] as? String) ?? "" },
                       ["user", "reasoning", "assistant", "function_call", "function_call_output", "user", "user"])
        XCTAssertEqual(input[1]["encrypted_content"] as? String, "abc", "the reasoning item goes back unchanged")
        XCTAssertEqual(input[3]["call_id"] as? String, "c1")
        XCTAssertEqual(input[3]["arguments"] as? String, #"{"b":1,"id":4}"#, "arguments are serialized with sorted keys")
        XCTAssertEqual(input[4]["output"] as? String, "pressed [4]", "the output holds text only")
        let parts = try XCTUnwrap(input[6]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["input_text", "input_image"])
        XCTAssertEqual(parts[1]["detail"] as? String, "original")
        XCTAssertTrue((parts[1]["image_url"] as? String ?? "").hasPrefix("data:image/jpeg;base64,"))
        let history1 = String(decoding: try JSONSerialization.data(withJSONObject: Array(input.dropLast()), options: [.sortedKeys]), as: UTF8.self)
        XCTAssertFalse(history1.contains("base64"), "no image is ever in the history part of the input")
        // Step N+1 starts with the bytes of step N, before the screen.
        let next = history + [.assistant(text: "", calls: [press]), .results([.init(call: press, outcome: DesktopToolResult(text: "ok"))], note: "")]
        let bodyNext = try provider(FakeTransport()).body(history: next, screen: DesktopScreenBlock(text: "other"), system: "sys", tools: [])
        let inputNext = try XCTUnwrap(try json(bodyNext)["input"] as? [[String: Any]])
        let before = try JSONSerialization.data(withJSONObject: Array(input.dropLast()), options: [.sortedKeys])
        let after = try JSONSerialization.data(withJSONObject: Array(inputNext.prefix(input.count - 1)), options: [.sortedKeys])
        XCTAssertEqual(before, after)
    }

    // MARK: S206: the stream

    func testACallCompletesWhenItsArgumentsAreDone() async throws {
        var reader = OpenAIResponsesStream()
        var done: [String] = []
        let recorded = call(index: 0, id: "call_a", name: "press", parts: [#"{"id""#, #": 7}"#])
            + [finishCall(index: 0, id: "call_a", name: "press", arguments: #"{"id": 7}"#)]
            + call(index: 1, id: "call_b", name: "done", parts: [#"{"summary":"ok"}"#])
            + [finishCall(index: 1, id: "call_b", name: "done", arguments: #"{"summary":"ok"}"#), completed()]
        var firstFinishedAt: Int?
        for (index, line) in recorded.enumerated() {
            for finished in try reader.feed(line) {
                if firstFinishedAt == nil { firstFinishedAt = index }
                done.append(finished.id + ":" + finished.name)
            }
        }
        XCTAssertEqual(done, ["call_a:press", "call_b:done"])
        XCTAssertEqual(firstFinishedAt, 3, "press runs when its arguments are done, before the second call starts")
        XCTAssertEqual(reader.stopReason, "tool_calls")
        XCTAssertTrue(reader.finish().isEmpty, "a call completes once")
    }

    func testTextReasoningUsageAndFirstTokenAreRead() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var now = start
        var reader = OpenAIResponsesStream(start: start, clock: { now })
        now = start.addingTimeInterval(0.3)
        _ = try reader.feed(event("response.output_item.added", ["item": ["type": "reasoning", "id": "rs_1"]]))
        XCTAssertNil(reader.firstToken, "an added item is not a delta")
        now = start.addingTimeInterval(0.7)
        _ = try reader.feed(event("response.output_text.delta", ["delta": "Hel"]))
        now = start.addingTimeInterval(1.1)
        _ = try reader.feed(event("response.output_text.delta", ["delta": "lo"]))
        _ = try reader.feed(event("response.output_item.done", ["item": ["type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "zz"]]))
        _ = try reader.feed(completed(input: 1_402 + 9_216, cached: 9_216, output: 64))
        XCTAssertEqual(reader.text, "Hello")
        XCTAssertEqual(reader.firstToken ?? -1, 0.7, accuracy: 0.0001)
        XCTAssertEqual(reader.usage, DesktopUsage(input: 1_402, output: 64, cacheRead: 9_216, cacheWrite: nil))
        XCTAssertEqual(reader.opaque, [#"{"encrypted_content":"zz","id":"rs_1","summary":[],"type":"reasoning"}"#])
        XCTAssertEqual(reader.stopReason, "stop")
    }

    func testFailureIncompleteAndErrorEventsThrowTheMessage() async {
        var failed = OpenAIResponsesStream()
        XCTAssertThrowsError(try failed.feed(event("response.failed", ["response": ["error": ["message": "Rate limit"]]]))) {
            XCTAssertEqual($0.localizedDescription, "OpenAI: Rate limit")
        }
        var incomplete = OpenAIResponsesStream()
        XCTAssertThrowsError(try incomplete.feed(event("response.incomplete", ["response": ["incomplete_details": ["reason": "max_output_tokens"]]]))) {
            XCTAssertTrue($0.localizedDescription.contains("max_output_tokens"))
        }
        var error = OpenAIResponsesStream()
        XCTAssertThrowsError(try error.feed(event("error", ["message": "Server had an error"]))) {
            XCTAssertEqual($0.localizedDescription, "OpenAI: Server had an error")
        }
    }

    // MARK: S207: reasoning items travel on the turn

    func testAReasoningItemReachesTheTurnAndTheHistoryKeepsItAppendOnly() async throws {
        let transport = FakeTransport()
        transport.batches = [[event("response.output_item.done", ["item": ["type": "reasoning", "id": "rs_9", "summary": [], "encrypted_content": "q"]])]
            + call(index: 1, id: "a", name: "press", parts: [#"{"id": 3}"#]) + [finishCall(index: 1, id: "a", name: "press", arguments: #"{"id": 3}"#), completed()]]
        let turn = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(turn.opaque.count, 1)
        var history = DesktopHistory(head: "go")
        history.add(text: turn.text, calls: turn.calls, results: [], note: "", opaque: turn.opaque)
        guard case .assistant(_, _, let opaque) = history.messages[1] else { return XCTFail("expected an assistant message") }
        XCTAssertEqual(opaque, turn.opaque)
        let anthropic = try json(AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: transport)
            .body(history: history.messages, screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: anthropic), as: UTF8.self).contains("encrypted_content"), "Anthropic ignores opaque items")
    }

    // MARK: The turn, end to end

    func testWaitRunsOnlyAfterTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [
            call(index: 0, id: "call_a", name: "type_text", parts: [#"{"text": "status?"}"#]) + [finishCall(index: 0, id: "call_a", name: "type_text", arguments: #"{"text": "status?"}"#)]
                + call(index: 1, id: "call_b", name: "wait", parts: ["{}"]) + [finishCall(index: 1, id: "call_b", name: "wait", arguments: "{}")],
            [completed()],
        ]
        let ran = LockedBox<[String]>([])
        let turn = Task {
            try await self.provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { call in
                ran.append(call.name)
                return DesktopToolResult(text: "ok")
            }
        }
        for _ in 0..<500 where ran.value.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(ran.value, ["type_text"], "the wait is complete but the stream is still open")
        transport.release()
        _ = try await turn.value
        XCTAssertEqual(ran.value, ["type_text", "wait"])
    }

    func testAToolCallRunsTheMomentItIsCompleteNotWhenTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [
            call(index: 0, id: "call_a", name: "press", parts: [#"{"id": 7}"#]) + [finishCall(index: 0, id: "call_a", name: "press", arguments: #"{"id": 7}"#)]
                + call(index: 1, id: "call_b", name: "done", parts: [#"{"summary":"#]),
            [event("response.function_call_arguments.delta", ["item_id": "fc_call_b", "delta": #""ok"}"#]), finishCall(index: 1, id: "call_b", name: "done", arguments: #"{"summary":"ok"}"#), completed(input: 50, cached: 10, output: 5)],
        ]
        let ran = LockedBox<[String]>([])
        let turn = Task {
            try await self.provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { call in
                ran.append(call.name)
                return DesktopToolResult(text: "ok")
            }
        }
        for _ in 0..<500 where ran.value.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(ran.value, ["press"], "the first call ran while the second was still streaming")
        transport.release()
        let result = try await turn.value
        XCTAssertEqual(ran.value, ["press", "done"])
        XCTAssertEqual(result.calls.map(\.id), ["call_a", "call_b"])
        XCTAssertEqual(result.calls[0].args["id"] as? Int, 7)
        XCTAssertEqual(result.calls[1].args["summary"] as? String, "ok")
        XCTAssertEqual(result.stopReason, "tool_calls")
        XCTAssertEqual(result.usage, DesktopUsage(input: 40, output: 5, cacheRead: 10, cacheWrite: nil))
        XCTAssertNotNil(result.firstCall)
    }

    func testTextIsKeptAndBrokenArgumentsAreFlagged() async throws {
        let transport = FakeTransport()
        transport.batches = [[event("response.output_text.delta", ["delta": "Hel"]), event("response.output_text.delta", ["delta": "lo"])]
            + call(index: 0, id: "a", name: "press", parts: [#"{"id": "#]) + [finishCall(index: 0, id: "a", name: "press", arguments: #"{"id": "#), completed()]]
        let result = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.text, "Hello")
        XCTAssertEqual(result.calls.first?.malformed, true)
    }

    func testARequestWithNoArgumentsGivesEmptyArguments() async throws {
        let transport = FakeTransport()
        transport.batches = [call(index: 0, id: "a", name: "screenshot", parts: []) + [finishCall(index: 0, id: "a", name: "screenshot", arguments: ""), completed()]]
        let result = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.calls.first?.malformed, false)
        XCTAssertTrue(result.calls.first?.args.isEmpty ?? false)
    }

    func testTheRequestCarriesTheBearerKeyToTheResponsesEndpoint() async throws {
        let transport = FakeTransport()
        transport.batches = [[completed()]]
        _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.headers["authorization"], "Bearer sk-test")
    }

    func testAnHTTPErrorBecomesAMessageWithoutTheKey() async {
        let transport = FakeTransport()
        transport.status = 401
        transport.batches = [[#"{"error":{"message":"Incorrect API key provided"}}"#]]
        do {
            _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "OpenAI HTTP 401: Incorrect API key provided")
            XCTAssertFalse(error.localizedDescription.contains("sk-test"))
        }
    }

    func testAMissingKeySendsNothing() async {
        let transport = FakeTransport()
        do {
            _ = try await provider(transport, key: nil).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testWarmOpensTheConnectionToTheEndpoint() async {
        let transport = FakeTransport()
        await provider(transport).warm()
        XCTAssertEqual(transport.warmed, [OpenAIDesktopProvider.endpoint])
    }

    // MARK: S208, S210

    func testTheDefaultsAreTheNewModelsAndASavedModelStays() async throws {
        XCTAssertEqual(AnthropicDesktopProvider.defaultModel, "claude-sonnet-5-5")
        XCTAssertEqual(OpenAIDesktopProvider.defaultModel, "gpt-6.1-terra")
        var settings = Config.DesktopControl()
        XCTAssertEqual(settings.effectiveAgentModel, "claude-sonnet-5-5")
        settings.agentProvider = .openai
        XCTAssertEqual(settings.effectiveAgentModel, "gpt-6.1-terra")
        XCTAssertEqual(settings.agentProvider.modelPlaceholder, "gpt-6.1-terra")
        var saved = Config.DesktopControl(agentProvider: .openai, agentModel: "gpt-5-mini")
        XCTAssertEqual(saved.effectiveAgentModel, "gpt-5-mini")
        var config = Config()
        config.desktopControl = saved
        let text = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        XCTAssertTrue(text.contains("gpt-5-mini"), "the saved name is written back as it was")
        saved.agentModel = "claude-haiku-5-5"
        XCTAssertEqual(saved.effectiveAgentModel, "claude-haiku-5-5")
    }

    func testTheSummaryWritersKeepTheCheapModelsAndOpenAIUsesResponses() async throws {
        XCTAssertEqual(AnthropicSummaryWriter.model, "claude-haiku-5-5")
        XCTAssertEqual(OpenAISummaryWriter.model, "gpt-5-mini")
        let transport = FakeTransport()
        transport.batches = [[#"{"output":[{"type":"reasoning","id":"rs"},{"type":"message","content":[{"type":"output_text","text":"The summary."}]}],"usage":{"input_tokens":30,"input_tokens_details":{"cached_tokens":10},"output_tokens":4}}"#]]
        let writer = OpenAISummaryWriter(key: { "sk-test" }, transport: transport)
        let summary = try await writer.summarize("steps")
        XCTAssertEqual(summary.text, "The summary.")
        XCTAssertEqual(summary.usage, DesktopUsage(input: 20, output: 4, cacheRead: 10, cacheWrite: nil))
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.openai.com/v1/responses")
        let body = try json(request.body)
        XCTAssertEqual(body["model"] as? String, "gpt-5-mini")
        XCTAssertNil(body["tools"])
        XCTAssertEqual(body["store"] as? Bool, false)
    }
}

final class DesktopProvidersTests: XCTestCase {
    private func providers(anthropic: String? = nil, openai: String? = nil, codex: DesktopCodexServer? = nil) -> DesktopProviders {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        if let anthropic { keys.save(anthropic, for: .anthropic) }
        if let openai { keys.save(openai, for: .openai) }
        return DesktopProviders(keys: keys, transport: FakeTransport(), codex: codex)
    }

    private func ready(_ choice: DesktopProviders.Choice, file: StaticString = #filePath, line: UInt = #line) -> DesktopModelProvider? {
        guard case .ready(let provider) = choice else { XCTFail("expected a provider", file: file, line: line); return nil }
        return provider
    }

    private func missing(_ choice: DesktopProviders.Choice, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case .missing(let text) = choice else { XCTFail("expected a missing message", file: file, line: line); return "" }
        return text
    }

    func testTheDefaultIsAnthropicSonnet() {
        let settings = Config.DesktopControl()
        XCTAssertEqual(settings.agentProvider, .anthropic)
        XCTAssertEqual(settings.effectiveAgentModel, "claude-sonnet-5-5")
        XCTAssertEqual(ready(providers(anthropic: "sk-ant-x").resolve(settings))?.name, "Anthropic claude-sonnet-5-5")
    }

    func testOpenAIUsesTheOpenAIKeyAndItsDefaultModel() {
        var settings = Config.DesktopControl()
        settings.agentProvider = .openai
        XCTAssertEqual(settings.effectiveAgentModel, "gpt-6.1-terra")
        XCTAssertTrue(ready(providers(openai: "sk-x").resolve(settings)) is OpenAIDesktopProvider)
        XCTAssertEqual(ready(providers(openai: "sk-x").resolve(settings))?.name, "OpenAI gpt-6.1-terra")
    }

    func testAChosenModelIsUsedAndABlankOneFallsBackToTheDefault() {
        var settings = Config.DesktopControl(agentProvider: .anthropic, agentModel: "claude-haiku-5-5")
        XCTAssertEqual(ready(providers(anthropic: "k").resolve(settings))?.name, "Anthropic claude-haiku-5-5")
        settings.agentModel = "   "
        XCTAssertEqual(ready(providers(anthropic: "k").resolve(settings))?.name, "Anthropic claude-sonnet-5-5")
    }

    func testAMissingKeyNamesTheKeyAndWhereToSetIt() {
        var settings = Config.DesktopControl()
        let anthropic = missing(providers(openai: "sk-x").resolve(settings))
        XCTAssertTrue(anthropic.contains("Anthropic key") && anthropic.contains("Settings"), anthropic)
        settings.agentProvider = .openai
        let openai = missing(providers(anthropic: "k").resolve(settings))
        XCTAssertTrue(openai.contains("OpenAI key") && openai.contains("Settings"), openai)
        XCTAssertEqual(missing(providers(anthropic: "").resolve(Config.DesktopControl())), DesktopProviders.missingAnthropicKey, "a blank key is no key")
    }

    func testChatGPTNeedsTheCodexCLI() {
        var settings = Config.DesktopControl()
        settings.agentProvider = .chatgpt
        XCTAssertEqual(missing(providers().resolve(settings)), DesktopProviders.missingCodex)
        let server = DesktopCodexServer(launcher: FakeCodexLauncher(process: FakeCodexProcess()))
        let provider = ready(providers(codex: server).resolve(settings))
        XCTAssertTrue(provider is CodexDesktopProvider)
        XCTAssertEqual(provider?.name, "ChatGPT plan")
    }

    func testTheChoiceSurvivesAConfigRoundTripAndAnOldFileKeepsTheDefaults() throws {
        var config = Config()
        config.desktopControl.agentProvider = .chatgpt
        config.desktopControl.agentModel = "gpt-5.5"
        let decoded = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.desktopControl.agentProvider, .chatgpt)
        XCTAssertEqual(decoded.desktopControl.agentModel, "gpt-5.5")

        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled": true, "agentEndPauseSeconds": 1.2}"#.utf8))
        XCTAssertEqual(old.agentProvider, .anthropic)
        XCTAssertEqual(old.agentModel, "")
        XCTAssertTrue(old.enabled)

        let unknown = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"agentProvider": "gemini"}"#.utf8))
        XCTAssertEqual(unknown.agentProvider, .anthropic, "a provider this version does not know falls back to the default")
    }

    func testSanitizingTrimsTheModelName() {
        var config = Config()
        config.desktopControl.agentModel = "  gpt-5-mini \n"
        XCTAssertEqual(config.sanitized().desktopControl.agentModel, "gpt-5-mini")
    }
}
