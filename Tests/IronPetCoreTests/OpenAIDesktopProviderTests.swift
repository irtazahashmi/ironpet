import XCTest
@testable import IronPetCore
import IronPetKit

final class OpenAIDesktopProviderTests: XCTestCase {
    private func chunk(_ delta: [String: Any], finish: String? = nil) -> String {
        var choice: [String: Any] = ["index": 0, "delta": delta]
        if let finish { choice["finish_reason"] = finish }
        return "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: ["choices": [choice]]), as: UTF8.self)
    }

    private func call(index: Int, id: String, name: String, parts: [String]) -> [String] {
        var lines = [chunk(["tool_calls": [["index": index, "id": id, "type": "function", "function": ["name": name, "arguments": ""]]]])]
        for part in parts { lines.append(chunk(["tool_calls": [["index": index, "function": ["arguments": part]]]])) }
        return lines
    }

    private func provider(_ transport: FakeTransport, model: String = OpenAIDesktopProvider.defaultModel, key: String? = "sk-test") -> OpenAIDesktopProvider {
        OpenAIDesktopProvider(model: model, key: { key }, transport: transport)
    }

    // MARK: The request

    func testTheRequestStreamsWithLowEffortAndFunctionTools() throws {
        let body = try provider(FakeTransport()).body(history: [.user("hello")], screen: DesktopScreenBlock(text: ""), system: "be quick", tools: DesktopAgentTools.all)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "gpt-5-mini")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 32)
        XCTAssertEqual(tools.first?["type"] as? String, "function")
        XCTAssertNotNil((tools.first?["function"] as? [String: Any])?["parameters"])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user", "user"], "the screen is its own last message")
        XCTAssertEqual(messages[0]["content"] as? String, "be quick")
    }

    func testAModelWithoutReasoningGetsNoEffort() throws {
        let body = try provider(FakeTransport(), model: "gpt-4.1").body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["reasoning_effort"])
        XCTAssertEqual(json["model"] as? String, "gpt-4.1")
    }

    // S135
    func testTheHistoryIsToolMessagesAndTheScreenIsTheLastUserMessage() async throws {
        let press = DesktopToolCall(id: "c1", name: "press", args: ["id": 4, "b": 1])
        let history: [DesktopMessage] = [
            .user("go"), .assistant(text: "", calls: [press]),
            .results([.init(call: press, outcome: DesktopToolResult(text: "pressed [4]"))], note: ""),
        ]
        let screen = DesktopScreenBlock(text: "New screen:\nFrontmost app: A", picture: DesktopPicture(data: Data([1, 2]), mediaType: "image/jpeg"))
        let body = try provider(FakeTransport()).body(history: history, screen: screen, system: "sys", tools: [])
        let messages = try XCTUnwrap((JSONSerialization.jsonObject(with: body) as? [String: Any])?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user", "assistant", "tool", "user"])
        let calls = try XCTUnwrap(messages[2]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.first?["id"] as? String, "c1")
        let function = try XCTUnwrap(calls.first?["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "press")
        XCTAssertEqual(function["arguments"] as? String, #"{"b":1,"id":4}"#, "arguments are serialized with sorted keys")
        XCTAssertTrue(messages[2]["content"] is NSNull, "an assistant turn with only calls has null content")
        XCTAssertEqual(messages[3]["tool_call_id"] as? String, "c1")
        XCTAssertEqual(messages[3]["content"] as? String, "pressed [4]", "the tool message holds text only")
        let parts = try XCTUnwrap(messages[4]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text", "image_url"])
        XCTAssertTrue(((parts[1]["image_url"] as? [String: Any])?["url"] as? String ?? "").hasPrefix("data:image/jpeg;base64,"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("cache_control"))
        // Step N+1 starts with the bytes of step N, before the screen.
        let next = history + [.assistant(text: "", calls: [press]), .results([.init(call: press, outcome: DesktopToolResult(text: "ok"))], note: "")]
        let bodyNext = try provider(FakeTransport()).body(history: next, screen: DesktopScreenBlock(text: "other"), system: "sys", tools: [])
        let before = try JSONSerialization.data(withJSONObject: Array(messages.dropLast()), options: [.sortedKeys])
        let afterMessages = try XCTUnwrap((JSONSerialization.jsonObject(with: bodyNext) as? [String: Any])?["messages"] as? [[String: Any]])
        let after = try JSONSerialization.data(withJSONObject: Array(afterMessages.prefix(messages.count - 1)), options: [.sortedKeys])
        XCTAssertEqual(before, after)
    }

    // MARK: The stream

    func testTheParserCompletesACallWhenTheNextOneStartsAndTheLastWhenTheChoiceFinishes() throws {
        var reader = OpenAIStream()
        var done: [String] = []
        let recorded = call(index: 0, id: "call_a", name: "press", parts: [#"{"id""#, #": 7}"#])
            + call(index: 1, id: "call_b", name: "done", parts: [#"{"summary":"ok"}"#])
            + [chunk([:], finish: "tool_calls"), "data: [DONE]"]
        var firstFinishedAt: Int?
        for (index, line) in recorded.enumerated() {
            for finished in try reader.feed(line) {
                if firstFinishedAt == nil { firstFinishedAt = index }
                done.append(finished.name)
            }
        }
        XCTAssertEqual(done, ["press", "done"])
        XCTAssertEqual(firstFinishedAt, 3, "press is complete as soon as the second call's first chunk arrives, not at the end")
        XCTAssertEqual(reader.stopReason, "tool_calls")
        XCTAssertTrue(reader.finish().isEmpty, "a call completes once")
    }

    func testWaitForReplyRunsOnlyAfterTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [
            call(index: 0, id: "call_a", name: "type_text", parts: [#"{"text": "status?"}"#]) + call(index: 1, id: "call_b", name: "wait_for_reply", parts: ["{}"])
                + call(index: 2, id: "call_c", name: "done", parts: [#"{"summary":"#]),
            [chunk(["tool_calls": [["index": 2, "function": ["arguments": #""x"}"#]]]]), chunk([:], finish: "tool_calls"), "data: [DONE]"],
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
        XCTAssertEqual(ran.value, ["type_text", "wait_for_reply", "done"])
    }

    func testAToolCallRunsTheMomentItIsCompleteNotWhenTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [
            call(index: 0, id: "call_a", name: "press", parts: [#"{"id": 7}"#]) + call(index: 1, id: "call_b", name: "done", parts: [#"{"summary":"#]),
            [chunk(["tool_calls": [["index": 1, "function": ["arguments": #""ok"}"#]]]]), chunk([:], finish: "tool_calls"), "data: [DONE]"],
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
        XCTAssertNotNil(result.firstCall)
    }

    func testTextIsKeptAndBrokenArgumentsAreFlagged() async throws {
        let transport = FakeTransport()
        transport.batches = [[chunk(["content": "Hel"]), chunk(["content": "lo"])] + call(index: 0, id: "a", name: "press", parts: [#"{"id": "#]) + [chunk([:], finish: "tool_calls")]]
        let result = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.text, "Hello")
        XCTAssertEqual(result.calls.first?.malformed, true)
    }

    func testARequestWithNoArgumentsGivesEmptyArguments() async throws {
        let transport = FakeTransport()
        transport.batches = [call(index: 0, id: "a", name: "screenshot", parts: []) + [chunk([:], finish: "tool_calls")]]
        let result = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.calls.first?.malformed, false)
        XCTAssertTrue(result.calls.first?.args.isEmpty ?? false)
    }

    func testTheRequestCarriesTheBearerKey() async throws {
        let transport = FakeTransport()
        transport.batches = [[chunk([:], finish: "stop")]]
        _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.openai.com/v1/chat/completions")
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

    func testTheDefaultIsAnthropicHaiku() {
        let settings = Config.DesktopControl()
        XCTAssertEqual(settings.agentProvider, .anthropic)
        XCTAssertEqual(settings.effectiveAgentModel, "claude-haiku-5-5")
        XCTAssertEqual(ready(providers(anthropic: "sk-ant-x").resolve(settings))?.name, "Anthropic claude-haiku-5-5")
    }

    func testOpenAIUsesTheOpenAIKeyAndItsDefaultModel() {
        var settings = Config.DesktopControl()
        settings.agentProvider = .openai
        XCTAssertEqual(settings.effectiveAgentModel, "gpt-5-mini")
        XCTAssertTrue(ready(providers(openai: "sk-x").resolve(settings)) is OpenAIDesktopProvider)
        XCTAssertEqual(ready(providers(openai: "sk-x").resolve(settings))?.name, "OpenAI gpt-5-mini")
    }

    func testAChosenModelIsUsedAndABlankOneFallsBackToTheDefault() {
        var settings = Config.DesktopControl(agentProvider: .anthropic, agentModel: "claude-sonnet-5-5")
        XCTAssertEqual(ready(providers(anthropic: "k").resolve(settings))?.name, "Anthropic claude-sonnet-5-5")
        settings.agentModel = "   "
        XCTAssertEqual(ready(providers(anthropic: "k").resolve(settings))?.name, "Anthropic claude-haiku-5-5")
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
