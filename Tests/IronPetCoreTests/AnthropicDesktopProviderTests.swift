import XCTest
@testable import IronPetCore

/// A transport that hands the provider the lines of a canned stream, and lets a test hold the rest back until it has seen something.
final class FakeTransport: DesktopModelTransport, @unchecked Sendable {
    var status = 200
    var requests: [DesktopHTTPRequest] = []
    var warmed: [URL] = []
    /// Each element is one batch of lines. The stream waits for `release` between batches.
    var batches: [[String]] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private let lock = NSLock()
    private var released = 0

    func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream {
        requests.append(request)
        let batches = self.batches
        let lines = AsyncThrowingStream<String, Error> { continuation in
            Task {
                for (index, batch) in batches.enumerated() {
                    if index > 0 { await self.waitForRelease(index) }
                    for line in batch { continuation.yield(line) }
                }
                continuation.finish()
            }
        }
        return DesktopHTTPStream(status: status, lines: lines)
    }

    func warm(_ url: URL) async { warmed.append(url) }

    private func waitForRelease(_ index: Int) async {
        while true {
            lock.lock(); let ok = released >= index; lock.unlock()
            if ok { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func release() { lock.lock(); released += 1; lock.unlock() }
}

final class AnthropicDesktopProviderTests: XCTestCase {
    private func data(_ object: [String: Any]) -> String { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) }

    /// The events of one tool call: start, argument chunks, stop.
    private func toolCall(index: Int, id: String, name: String, json: String) -> [String] {
        let half = json.index(json.startIndex, offsetBy: json.count / 2)
        return [
            data(["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()]]),
            data(["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": String(json[..<half])]]),
            data(["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": String(json[half...])]]),
            data(["type": "content_block_stop", "index": index]),
        ]
    }

    private func end(_ reason: String = "tool_use") -> [String] {
        [data(["type": "message_delta", "delta": ["stop_reason": reason]]), data(["type": "message_stop"])]
    }

    private func provider(_ transport: FakeTransport, model: String = AnthropicDesktopProvider.defaultModel, key: String? = "sk-ant-test") -> AnthropicDesktopProvider {
        AnthropicDesktopProvider(model: model, key: { key }, transport: transport)
    }

    // MARK: The request

    func testTheRequestUsesHaikuWithThinkingOffLowEffortAndEagerToolStreaming() throws {
        let body = try provider(FakeTransport()).body(history: [.user("hello")], system: "be quick", tools: DesktopAgentTools.all)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual((json["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        XCTAssertEqual((json["output_config"] as? [String: Any])?["effort"] as? String, "low")
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 31, "the prototype's 14 tools, system_key, wait_for_reply, wait_for_change, list_windows, read_window, focus_window, menu_bar, ask_main_agent, hand_over, hover, show_menu, draw, steps, read_text, edit_text, capture and trigger_rule")
        XCTAssertTrue(tools.allSatisfy { $0["eager_input_streaming"] as? Bool == true })
        let system = try XCTUnwrap((json["system"] as? [[String: Any]])?.first)
        XCTAssertEqual(system["text"] as? String, "be quick")
        XCTAssertNotNil(system["cache_control"], "the prompt is cached")
    }

    func testAnotherModelGetsNoThinkingSetting() throws {
        let body = try provider(FakeTransport(), model: "claude-sonnet-5-5").body(history: [.user("hi")], system: "s", tools: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["thinking"])
        XCTAssertEqual(json["model"] as? String, "claude-sonnet-5-5")
    }

    func testTheHistoryBecomesMessages() throws {
        let press = DesktopToolCall(id: "t1", name: "press", args: ["id": 4])
        let history: [DesktopMessage] = [
            .user("go"), .assistant(text: "", calls: [press]),
            .results([.init(call: press, outcome: DesktopToolResult(text: "pressed [4]", isError: false))], screen: "Frontmost app: A", image: Data([1, 2])),
        ]
        let messages = AnthropicDesktopProvider.wire(history)
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let use = try XCTUnwrap((messages[1]["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(use["type"] as? String, "tool_use")
        XCTAssertEqual(use["id"] as? String, "t1")
        let result = try XCTUnwrap((messages[2]["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(result["tool_use_id"] as? String, "t1")
        let parts = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text"], "the result holds only its text and the new screen")
        XCTAssertTrue((parts[0]["text"] as? String ?? "").contains("New screen:\nFrontmost app: A"))
        let content = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["tool_result", "image", "text"], "the screenshot follows the results")
        XCTAssertTrue((content[2]["text"] as? String ?? "").contains("click_at and drag pixels refer to it"))
    }

    func testAnErrorResultDropsItsOwnImage() throws {
        let call = DesktopToolCall(id: "t1", name: "press")
        let failed = DesktopToolResult(text: "error: gone", image: Data([9]), isError: true)
        let messages = AnthropicDesktopProvider.wire([.results([.init(call: call, outcome: failed)], screen: "s", image: Data([1]))])
        let content = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["tool_result", "image", "text"])
        XCTAssertEqual(content[0]["is_error"] as? Bool, true)
        let parts = try XCTUnwrap(content[0]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text"], "the error's own image is dropped")
    }

    func testAnErrorResultIsMarked() throws {
        let call = DesktopToolCall(id: "t1", name: "press")
        let messages = AnthropicDesktopProvider.wire([.results([.init(call: call, outcome: DesktopToolResult(text: "error: gone", isError: true))], screen: "s", image: nil)])
        XCTAssertEqual((messages[0]["content"] as? [[String: Any]])?.first?["is_error"] as? Bool, true)
    }

    // MARK: The stream

    func testWaitForReplyRunsOnlyAfterTheStreamEndsAndHoldsTheCallsAfterIt() async throws {
        let transport = FakeTransport()
        transport.batches = [
            toolCall(index: 0, id: "a", name: "type_text", json: #"{"text": "status?"}"#) + toolCall(index: 1, id: "b", name: "wait_for_reply", json: "{}")
                + toolCall(index: 2, id: "c", name: "done", json: #"{"summary": "x"}"#),
            end(),
        ]
        let ran = LockedBox<[String]>([])
        let turn = Task {
            try await self.provider(transport).turn(history: [.user("go")], system: "s", tools: DesktopAgentTools.all) { call in
                ran.append(call.name)
                return DesktopToolResult(text: "ok")
            }
        }
        for _ in 0..<500 where ran.value.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(ran.value, ["type_text"], "the wait and the call after it do not run while the stream is open")
        transport.release()
        let result = try await turn.value
        XCTAssertEqual(ran.value, ["type_text", "wait_for_reply", "done"], "in the model's order, after the stream ended")
        XCTAssertEqual(result.calls.map(\.name), ["type_text", "wait_for_reply", "done"])
        XCTAssertEqual(result.stopReason, "tool_use")
    }

    func testAToolCallRunsTheMomentItFinishesStreamingNotWhenTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [toolCall(index: 0, id: "a", name: "press", json: #"{"id": 7}"#), toolCall(index: 1, id: "b", name: "done", json: #"{"summary": "ok"}"#) + end()]
        let ran = LockedBox<[String]>([])
        let turn = Task {
            try await self.provider(transport).turn(history: [.user("go")], system: "s", tools: DesktopAgentTools.all) { call in
                ran.append(call.name)
                return DesktopToolResult(text: "ok")
            }
        }
        for _ in 0..<500 where ran.value.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(ran.value, ["press"], "the first call ran while the second had not streamed yet")
        transport.release()
        let result = try await turn.value
        XCTAssertEqual(ran.value, ["press", "done"])
        XCTAssertEqual(result.calls.map(\.name), ["press", "done"])
        XCTAssertEqual(result.calls[0].args["id"] as? Int, 7)
        XCTAssertEqual(result.calls[0].id, "a")
        XCTAssertEqual(result.stopReason, "tool_use")
        XCTAssertNotNil(result.firstCall)
    }

    func testTextIsKeptAndABrokenArgumentStringIsFlagged() async throws {
        let transport = FakeTransport()
        transport.batches = [[
            data(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
            data(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Hello"]]),
            data(["type": "content_block_stop", "index": 0]),
        ] + toolCall(index: 1, id: "a", name: "press", json: #"{"id": "#) + end()]
        let result = try await provider(transport).turn(history: [.user("go")], system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.text, "Hello")
        XCTAssertEqual(result.calls.first?.malformed, true)
    }

    func testTheRequestCarriesTheKeyAndVersionHeaders() async throws {
        let transport = FakeTransport()
        transport.batches = [end("end_turn")]
        _ = try await provider(transport).turn(history: [.user("go")], system: "s", tools: []) { _ in DesktopToolResult(text: "") }
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.headers["x-api-key"], "sk-ant-test")
        XCTAssertNotNil(request.headers["anthropic-version"])
    }

    func testAnHTTPErrorBecomesAMessageWithoutTheKey() async {
        let transport = FakeTransport()
        transport.status = 401
        transport.batches = [[#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#]]
        do {
            _ = try await provider(transport).turn(history: [.user("go")], system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Anthropic HTTP 401: invalid x-api-key")
            XCTAssertFalse(error.localizedDescription.contains("sk-ant"))
        }
    }

    func testAMissingKeyThrowsBeforeAnyRequest() async {
        let transport = FakeTransport()
        do {
            _ = try await provider(transport, key: nil).turn(history: [.user("go")], system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testAStreamErrorEventThrows() async {
        let transport = FakeTransport()
        transport.batches = [[data(["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]])]]
        do {
            _ = try await provider(transport).turn(history: [.user("go")], system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Anthropic: Overloaded")
        }
    }

    func testWarmOpensTheConnectionToTheEndpoint() async {
        let transport = FakeTransport()
        await provider(transport).warm()
        XCTAssertEqual(transport.warmed, [AnthropicDesktopProvider.endpoint])
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func append<Element>(_ element: Element) where Value == [Element] { lock.lock(); stored.append(element); lock.unlock() }
}
