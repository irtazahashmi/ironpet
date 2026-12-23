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
        let body = try provider(FakeTransport(), model: "claude-haiku-5-5").body(history: [.user("hello")], screen: DesktopScreenBlock(text: ""), system: "be quick", tools: DesktopAgentTools.all)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual((json["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        XCTAssertEqual((json["output_config"] as? [String: Any])?["effort"] as? String, "low")
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 32, "the prototype's 14 tools, system_key, wait, element_at, list_windows, read_window, focus_window, menu_bar, ask_main_agent, hand_over, hover, show_menu, draw, steps, read_text, edit_text, capture, trigger_rule and set_effort")
        XCTAssertEqual(DesktopAgentTools.tools(effort: false).count, 31, "a model that cannot change effort gets all but set_effort")
        XCTAssertTrue(tools.allSatisfy { $0["eager_input_streaming"] as? Bool == true })
        let system = try XCTUnwrap((json["system"] as? [[String: Any]])?.first)
        XCTAssertEqual(system["text"] as? String, "be quick")
        XCTAssertNotNil(system["cache_control"], "the prompt is cached")
    }

    func testAnotherModelGetsNoThinkingSetting() throws {
        let body = try provider(FakeTransport(), model: "claude-sonnet-5-5").body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["thinking"])
        XCTAssertEqual(json["model"] as? String, "claude-sonnet-5-5")
    }

    private func decoded(_ body: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func count(of key: String, in data: Data) -> Int {
        String(decoding: data, as: UTF8.self).components(separatedBy: "\"\(key)\"").count - 1
    }

    // S130
    func testTheHistoryIsTextAndTheScreenFollowsAfterTheLastResult() async throws {
        let open = DesktopToolCall(id: "t1", name: "open_url", args: ["url": "https://youtube.com"])
        let history: [DesktopMessage] = [
            .user("Open YouTube"), .assistant(text: "", calls: [open]),
            .results([.init(call: open, outcome: DesktopToolResult(text: "opened https://youtube.com"))], note: ""),
        ]
        let screen = DesktopScreenBlock(text: "New screen:\nFrontmost app: Chrome",
                                        picture: DesktopPicture(data: Data([1, 2]), mediaType: "image/jpeg", width: 4, height: 2))
        let body = try provider(FakeTransport()).body(history: history, screen: screen, system: "s", tools: [])
        let json = try decoded(body)
        let system = try XCTUnwrap(json["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 1)
        XCTAssertNotNil(system[0]["cache_control"])
        XCTAssertFalse(((json["tools"] as? [[String: Any]]) ?? []).contains { $0["cache_control"] != nil }, "no tool carries cache_control")
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let blocks = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["tool_result", "text", "image"])
        XCTAssertNotNil(blocks[0]["cache_control"], "the breakpoint sits on the last block of the stored history")
        XCTAssertNil(blocks[1]["cache_control"])
        XCTAssertNil(blocks[2]["cache_control"])
        XCTAssertEqual((blocks[1]["text"] as? String), "New screen:\nFrontmost app: Chrome")
        XCTAssertEqual(((blocks[2]["source"] as? [String: Any])?["media_type"] as? String), "image/jpeg")
        XCTAssertEqual(count(of: "cache_control", in: body), 2, "two breakpoints: the system text and the history")
        let tail = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(tail.range(of: "\"image\"", options: .backwards)!.lowerBound > tail.range(of: "\"tool_result\"", options: .backwards)!.lowerBound)
    }

    // S131
    func testTheFirstRequestAlreadyHasTheSecondBreakpoint() async throws {
        let screen = DesktopScreenBlock(text: "Screen:\nA", picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"))
        let body = try provider(FakeTransport()).body(history: [.user("Open YouTube")], screen: screen, system: "s", tools: [])
        let messages = try XCTUnwrap(try decoded(body)["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        let blocks = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["text", "text", "image"])
        XCTAssertEqual(blocks[0]["text"] as? String, "Open YouTube")
        XCTAssertNotNil(blocks[0]["cache_control"])
        XCTAssertEqual(count(of: "cache_control", in: body), 2)
    }

    // S132
    func testTwoStepsShareTheirBytesAndKeyOrderDoesNotMatter() async throws {
        let first = DesktopToolCall(id: "a", name: "press", args: ["id": 4, "mode": "x", "zeta": 1])
        let second = DesktopToolCall(id: "b", name: "press", args: ["zeta": 1, "mode": "x", "id": 4])
        let stepN: [DesktopMessage] = [.user("go"), .assistant(text: "", calls: [first]),
                                       .results([.init(call: first, outcome: DesktopToolResult(text: "ok"))], note: "")]
        let stepN1 = stepN + [.assistant(text: "", calls: [second]), .results([.init(call: second, outcome: DesktopToolResult(text: "ok"))], note: "")]
        func stripped(_ body: Data) throws -> (tools: Data, system: Data, prefix: Data) {
            var json = try decoded(body)
            var messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
            func clean(_ value: Any) -> Any {
                if var dict = value as? [String: Any] { dict["cache_control"] = nil; return dict.mapValues(clean) }
                if let list = value as? [Any] { return list.map(clean) }
                return value
            }
            messages = messages.map { clean($0) as! [String: Any] }
            let screenless = messages.prefix(stepN.count).enumerated().map { index, message -> [String: Any] in
                guard index == stepN.count - 1, var blocks = message["content"] as? [[String: Any]] else { return message }
                blocks = blocks.filter { ($0["type"] as? String) == "tool_result" }
                var copy = message
                copy["content"] = blocks
                return copy
            }
            json["system"] = clean(json["system"]!)
            let opts: JSONSerialization.WritingOptions = [.sortedKeys]
            return (try JSONSerialization.data(withJSONObject: json["tools"] ?? [], options: opts),
                    try JSONSerialization.data(withJSONObject: json["system"]!, options: opts),
                    try JSONSerialization.data(withJSONObject: screenless, options: opts))
        }
        let p = provider(FakeTransport())
        let bodyN = try p.body(history: stepN, screen: DesktopScreenBlock(text: "screen 1", picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg")), system: "s", tools: DesktopAgentTools.all)
        let bodyN1 = try p.body(history: stepN1, screen: DesktopScreenBlock(text: "screen 2", picture: DesktopPicture(data: Data([2]), mediaType: "image/jpeg")), system: "s", tools: DesktopAgentTools.all)
        let a = try stripped(bodyN), b = try stripped(bodyN1)
        XCTAssertEqual(a.tools, b.tools)
        XCTAssertEqual(a.system, b.system)
        XCTAssertEqual(a.prefix, b.prefix, "messages of step N are byte-identical in step N+1")
        let again = try p.body(history: stepN, screen: DesktopScreenBlock(text: "screen 1", picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg")), system: "s", tools: DesktopAgentTools.all)
        XCTAssertEqual(bodyN, again, "the same input gives the same bytes")
        let reordered = try p.body(history: [.user("go"), .assistant(text: "", calls: [second])], screen: DesktopScreenBlock(text: ""), system: "s", tools: [])
        let original = try p.body(history: [.user("go"), .assistant(text: "", calls: [first])], screen: DesktopScreenBlock(text: ""), system: "s", tools: [])
        XCTAssertEqual(String(decoding: reordered, as: UTF8.self).replacingOccurrences(of: "\"b\"", with: "\"a\""), String(decoding: original, as: UTF8.self))
    }

    // S134
    func testAnErrorResultIsMarkedAndTheScreenStillFollows() async throws {
        let call = DesktopToolCall(id: "t1", name: "press")
        let history: [DesktopMessage] = [.user("go"), .assistant(text: "", calls: [call]),
                                         .results([.init(call: call, outcome: DesktopToolResult(text: "error: gone", image: Data([9]), isError: true))], note: "")]
        let body = try provider(FakeTransport()).body(history: history, screen: DesktopScreenBlock(text: "screen", picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg")), system: "s", tools: [])
        let messages = try XCTUnwrap(try decoded(body)["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["tool_result", "text", "image"])
        XCTAssertEqual(content[0]["is_error"] as? Bool, true)
        let parts = try XCTUnwrap(content[0]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text"], "the error's result holds text only")
    }

    // MARK: The stream

    func testWaitForReplyRunsOnlyAfterTheStreamEndsAndHoldsTheCallsAfterIt() async throws {
        let transport = FakeTransport()
        transport.batches = [
            toolCall(index: 0, id: "a", name: "type_text", json: #"{"text": "status?"}"#) + toolCall(index: 1, id: "b", name: "wait", json: "{}")
                + toolCall(index: 2, id: "c", name: "done", json: #"{"summary": "x"}"#),
            end(),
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
        XCTAssertEqual(ran.value, ["type_text"], "the wait and the call after it do not run while the stream is open")
        transport.release()
        let result = try await turn.value
        XCTAssertEqual(ran.value, ["type_text", "wait", "done"], "in the model's order, after the stream ended")
        XCTAssertEqual(result.calls.map(\.name), ["type_text", "wait", "done"])
        XCTAssertEqual(result.stopReason, "tool_use")
    }

    func testAToolCallRunsTheMomentItFinishesStreamingNotWhenTheStreamEnds() async throws {
        let transport = FakeTransport()
        transport.batches = [toolCall(index: 0, id: "a", name: "press", json: #"{"id": 7}"#), toolCall(index: 1, id: "b", name: "done", json: #"{"summary": "ok"}"#) + end()]
        let ran = LockedBox<[String]>([])
        let turn = Task {
            try await self.provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { call in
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
        let result = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
        XCTAssertEqual(result.text, "Hello")
        XCTAssertEqual(result.calls.first?.malformed, true)
    }

    func testTheRequestCarriesTheKeyAndVersionHeaders() async throws {
        let transport = FakeTransport()
        transport.batches = [end("end_turn")]
        _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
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
            _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Anthropic HTTP 401: invalid x-api-key")
            XCTAssertFalse(error.localizedDescription.contains("sk-ant"))
        }
    }

    func testAMissingKeyThrowsBeforeAnyRequest() async {
        let transport = FakeTransport()
        do {
            _ = try await provider(transport, key: nil).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testAStreamErrorEventThrows() async {
        let transport = FakeTransport()
        transport.batches = [[data(["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]])]]
        do {
            _ = try await provider(transport).turn(history: [.user("go")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "") }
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
