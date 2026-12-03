import XCTest
@testable import IronPetKit

private struct KeysByProvider: AgentKeyProviding {
    var keys: [AgentProvider: String]
    func apiKey(for provider: AgentProvider) -> String? { keys[provider] }
}

private let compatibleText = """
    data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Summary "}}]}

    data: {"choices":[{"index":0,"delta":{"content":"of the meeting."},"finish_reason":"stop"}]}

    data: [DONE]

    """

private let anthropicReply = """
    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello from Claude"}}

    event: message_stop
    data: {"type":"message_stop"}

    """

/// S4: with an Anthropic key and an OpenAI-compatible endpoint connected, chat goes to the chat model and meeting summaries to the summary model.
final class ModelRoutingTests: XCTestCase {
    private let endpoint = URL(string: "https://llm.example.com/v1/")!
    private let keys = KeysByProvider(keys: [.anthropic: "sk-ant", .compatible: "sk-gw"])

    private var routing: ModelRouting {
        ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat"),
                     summary: AgentConfig(provider: .compatible, model: "gateway-small", baseURL: endpoint))
    }

    func testAChatReplyGoesToTheChatProviderAndModel() async throws {
        let transport = ScriptedTransport([anthropicReply])
        let loop = AgentLoop(transport: transport, keys: keys, tools: [], system: "S")
        _ = try await loop.run("hi", history: [], config: routing.config(for: .chat))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].url, AnthropicAdapter.endpoint)
        XCTAssertEqual(transport.requests[0].headers["x-api-key"], "sk-ant")
        XCTAssertEqual(try transport.body(0)["model"] as? String, "claude-chat")
    }

    func testAMeetingSummaryGoesToTheSummaryProviderAndModel() async throws {
        let transport = ScriptedTransport([compatibleText])
        let summary = try await MeetingSummarizer(transport: transport, keys: keys, routing: routing).summarize(transcript: "Anna: ship it.")
        XCTAssertEqual(summary, "Summary of the meeting.")
        XCTAssertEqual(transport.requests[0].url.absoluteString, "https://llm.example.com/v1/chat/completions")
        XCTAssertEqual(transport.requests[0].headers["authorization"], "Bearer sk-gw")
        let body = try transport.body(0)
        XCTAssertEqual(body["model"] as? String, "gateway-small")
        XCTAssertNil(body["tools"], "a summary run has no tools")
        XCTAssertNil(transport.requests.first { $0.url == AnthropicAdapter.endpoint })
    }

    func testASummaryWithoutAChoiceOfItsOwnUsesTheChatModel() {
        let routing = ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat"))
        XCTAssertEqual(routing.config(for: .summary), routing.config(for: .chat))
    }

    func testTheEndpointNeedsAHttpBaseUrl() throws {
        XCTAssertEqual(ChatCompletionsAdapter.endpoint(baseURL: URL(string: "http://192.168.1.5:11434/v1")!)?.absoluteString, "http://192.168.1.5:11434/v1/chat/completions")
        XCTAssertNil(ChatCompletionsAdapter.endpoint(baseURL: URL(string: "file:///etc")!))
        XCTAssertNil(ChatCompletionsAdapter.endpoint(baseURL: nil))
        XCTAssertNil(ChatCompletionsAdapter.endpoint(baseURL: URL(string: "http://example.com/v1")!), "plain http to a public host would send the key in the clear")
        XCTAssertNotNil(ChatCompletionsAdapter.endpoint(baseURL: URL(string: "https://example.com/v1")!))
        XCTAssertThrowsError(try ChatCompletionsAdapter().request(system: "S", turns: [.user("x")], tools: [], config: AgentConfig(provider: .compatible, model: "m"), apiKey: "k"))
    }

    func testAToolCallArrivingInPiecesIsJoinedAndSentBackAsAToolMessage() async throws {
        let call = """
            data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"date_time","arguments":""}}]}}]}

            data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{}"}}]},"finish_reason":"tool_calls"}]}

            data: [DONE]

            """
        let transport = ScriptedTransport([call, compatibleText])
        let loop = AgentLoop(transport: transport, keys: keys, tools: [DateTimeTool()], system: "S")
        _ = try await loop.run("what day", history: [], config: AgentConfig(provider: .compatible, model: "m", baseURL: endpoint))
        let messages = try XCTUnwrap(try transport.body(1)["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.last?["role"] as? String, "tool")
        XCTAssertEqual(messages.last?["tool_call_id"] as? String, "call_1")
    }
}
