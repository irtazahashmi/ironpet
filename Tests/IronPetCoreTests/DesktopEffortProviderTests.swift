import XCTest
@testable import IronPetCore

/// Part BA against the three providers: the first request carries the start level, a change goes in the cache-safe form of each provider,
/// and models without it get no set_effort (S607, S609 to S611, S617 to S619).
final class DesktopEffortProviderTests: XCTestCase {
    private func json(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }

    private func step(_ number: Int, effort: String? = nil) -> [DesktopMessage] {
        // The call is the same with or without a change: only the level on its result differs.
        let call = DesktopToolCall(id: "c\(number)", name: "press", args: ["id": number])
        var result = DesktopMessage.Result(call: call, outcome: DesktopToolResult(text: "ok \(number)"))
        result.effort = effort
        return [.assistant(text: "", calls: [call]), .results([result], note: "")]
    }

    private func history(upTo steps: Int, changeAt: Int? = nil, level: String = "high") -> [DesktopMessage] {
        var out: [DesktopMessage] = [.user("play tetris")]
        for number in 1...steps { out += step(number, effort: number == changeAt ? level : nil) }
        return out
    }

    // MARK: S607: the first request

    func testTheFirstRequestCarriesLowEffortForBothProviders() throws {
        let transport = FakeTransport()
        let anthropic = try json(AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: transport)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertEqual((anthropic["output_config"] as? [String: Any])?["effort"] as? String, "low")
        let openAI = try json(OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: transport)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertEqual((openAI["reasoning"] as? [String: Any])?["effort"] as? String, "low")
    }

    func testTheStartLevelOfTheSettingsIsTheTopLevelEffort() throws {
        let transport = FakeTransport()
        let anthropic = try json(AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: transport, effort: .medium)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertEqual((anthropic["output_config"] as? [String: Any])?["effort"] as? String, "medium")
        let openAI = try json(OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: transport, effort: .high)
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
        XCTAssertEqual((openAI["reasoning"] as? [String: Any])?["effort"] as? String, "high")
    }

    // MARK: S609: Anthropic

    func testAnAnthropicChangeIsAnEffortOnlySystemMessageAfterTheResultAndTheTopLevelEffortStays() throws {
        let provider = AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
        let before = try json(provider.body(history: history(upTo: 3), screen: DesktopScreenBlock(text: "screen 3"), system: "s", tools: []))
        let after = try json(provider.body(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "screen 4"), system: "s", tools: []))
        XCTAssertEqual((after["output_config"] as? [String: Any])?["effort"] as? String, "low", "the top-level effort stays at the start level")
        let messages = try XCTUnwrap(after["messages"] as? [[String: Any]])
        let last = try XCTUnwrap(messages.last)
        XCTAssertEqual(last["role"] as? String, "system")
        XCTAssertEqual((last["content"] as? [Any])?.count, 0)
        XCTAssertEqual((last["output_config"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertEqual(messages.count, (try XCTUnwrap(before["messages"] as? [[String: Any]])).count + 1, "one message more, at the end")
        // Everything before the new message is the request of step 3 (its screen aside): the cached prefix is not touched.
        let sentBefore = try XCTUnwrap(before["messages"] as? [[String: Any]])
        for index in 0..<(sentBefore.count - 1) {
            XCTAssertEqual(try JSONSerialization.data(withJSONObject: messages[index], options: [.sortedKeys]),
                           try JSONSerialization.data(withJSONObject: sentBefore[index], options: [.sortedKeys]), "message \(index)")
        }
        XCTAssertEqual(messages[messages.count - 2]["role"] as? String, "user", "the system message follows the user message that carries the result and the screen")
    }

    func testTheCacheBreakpointAndTheScreenStayOnTheLastUserMessage() throws {
        let provider = AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
        let body = try json(provider.body(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "screen 4"), system: "s", tools: []))
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let user = messages[messages.count - 2]
        let blocks = try XCTUnwrap(user["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.last?["text"] as? String, "screen 4")
        XCTAssertNotNil(blocks.first(where: { $0["type"] as? String == "tool_result" })?["cache_control"], "the breakpoint is on the stored history")
    }

    func testEveryRequestOfATaskOnAPerMessageModelCarriesTheBetaHeaderAndOtherModelsDoNot() async throws {
        for (model, expected) in [("claude-sonnet-5-5", true), ("claude-opus-5-5", true), ("claude-haiku-5-5", false), ("claude-haiku-5", false), ("claude-sonnet-4-5", false)] {
            let transport = FakeTransport()
            transport.batches = [["data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}", "data: {\"type\":\"message_stop\"}"]]
            let provider = AnthropicDesktopProvider(model: model, key: { "k" }, transport: transport)
            XCTAssertEqual(provider.effortSupport, expected ? .perMessage : .none, model)
            _ = try await provider.turn(history: history(upTo: 1), screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
            let header = transport.requests.first?.headers["anthropic-beta"]
            XCTAssertEqual(header, expected ? "mid-conversation-output-config-2026-07-01" : nil, model)
        }
    }

    func testAModelWithoutPerMessageEffortNeverGetsASystemMessage() throws {
        let provider = AnthropicDesktopProvider(model: "claude-haiku-5-5", key: { "k" }, transport: FakeTransport())
        let body = try json(provider.body(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "s"), system: "s", tools: []))
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertFalse(messages.contains { $0["role"] as? String == "system" })
    }

    func testEveryAnthropicRequestAsksFor32000TokensAtEveryLevel() throws {
        let provider = AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
        for effort in ["low", "medium", "high"] {
            let body = try json(provider.body(history: history(upTo: 2, changeAt: 2, level: effort), screen: DesktopScreenBlock(text: ""), system: "s", tools: []))
            XCTAssertEqual(body["max_tokens"] as? Int, 32_000, effort)
        }
        XCTAssertEqual(try json(provider.body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []))["max_tokens"] as? Int, 32_000)
    }

    // MARK: S610: OpenAI

    func testAnOpenAIChangeIsAConfigurationUpdateItemBeforeTheNextUserMessageAndTheRequestEffortStays() throws {
        let provider = OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: FakeTransport())
        let body = try json(provider.body(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "screen 4"), system: "s", tools: []))
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let index = try XCTUnwrap(input.firstIndex { $0["type"] as? String == "configuration_update" })
        XCTAssertEqual((input[index]["reasoning"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertEqual(index, input.count - 2, "right before the screen, which is the next user message")
        XCTAssertEqual(input.last?["role"] as? String, "user")
        XCTAssertEqual(input[index - 1]["type"] as? String, "function_call_output", "after the result of the call")
    }

    func testAnOpenAIModelThatIsNotGPT6GetsNoConfigurationUpdate() throws {
        let provider = OpenAIDesktopProvider(model: "gpt-5-mini", key: { "k" }, transport: FakeTransport())
        XCTAssertEqual(provider.effortSupport, .none)
        let body = try json(provider.body(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "s"), system: "s", tools: []))
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertFalse(input.contains { $0["type"] as? String == "configuration_update" })
        XCTAssertEqual(OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: FakeTransport()).effortSupport, .perMessage)
    }

    func testAnOpenAI400ToTheUpdateIsFlaggedSoTheLoopCanTurnTheToolOff() async {
        let transport = FakeTransport()
        transport.status = 400
        transport.batches = [["{\"error\":{\"message\":\"Unknown item type configuration_update\"}}"]]
        let provider = OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: transport)
        do {
            _ = try await provider.turn(history: history(upTo: 3, changeAt: 3), screen: DesktopScreenBlock(text: "s"), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
            XCTFail("a 400 throws")
        } catch let error as DesktopProviderError {
            XCTAssertTrue(error.rejectedEffortUpdate)
        } catch {
            XCTFail("\(error)")
        }
        let plain = FakeTransport()
        plain.status = 400
        plain.batches = [["{\"error\":{\"message\":\"bad\"}}"]]
        do {
            _ = try await OpenAIDesktopProvider(model: "gpt-6.1-terra", key: { "k" }, transport: plain)
                .turn(history: history(upTo: 3), screen: DesktopScreenBlock(text: "s"), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
            XCTFail("a 400 throws")
        } catch let error as DesktopProviderError {
            XCTAssertFalse(error.rejectedEffortUpdate, "no update was in the request")
        } catch {
            XCTFail("\(error)")
        }
    }

    // MARK: S611: the ChatGPT plan

    func testTheCodexTurnCarriesTheLevelOfTheLastChange() {
        XCTAssertEqual(CodexDesktopProvider.effort(in: [.user("go")], start: .low), "low")
        XCTAssertEqual(CodexDesktopProvider.effort(in: history(upTo: 3, changeAt: 3), start: .low), "high")
        XCTAssertEqual(CodexDesktopProvider.effort(in: history(upTo: 3, changeAt: 2, level: "medium"), start: .low), "medium")
    }

    // MARK: S617: no per-message form, no tool

    func testSetEffortIsOfferedOnlyWhereTheProviderCanChangeIt() {
        XCTAssertTrue(DesktopAgentTools.all.contains { $0.name == "set_effort" })
        XCTAssertTrue(DesktopAgentTools.tools(effort: true).contains { $0.name == "set_effort" })
        XCTAssertFalse(DesktopAgentTools.tools(effort: false).contains { $0.name == "set_effort" })
        XCTAssertTrue(DesktopAgentPrompt.system(effort: true).contains(DesktopAgentPrompt.effortLine))
        XCTAssertFalse(DesktopAgentPrompt.system(effort: false).contains("set_effort"))
        XCTAssertEqual(DesktopAgentPrompt.effortLine, "- Your effort starts at the user's level. Call set_effort high before work that needs planning: a game, a target such as a score or a time, or many steps that depend on each other. Call set_effort low again for plain clicking and typing. Change it when the kind of work changes, not on every step.")
    }

    /// S621: the skill carries the same advice, and the bundled copy matches the file.
    func testTheDesktopSkillSaysWhenToRaiseAndLowerEffort() {
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("Call set_effort high before work that needs planning"), skill)
        XCTAssertTrue(skill.contains("low again for plain clicking and typing"))
    }

    // MARK: S618: the stall windows

    func testAThinkingBlockMayBeQuietFor60SecondsAtHighEffortAndFor30OtherwiseOnAnthropic() async throws {
        let guardrail = DesktopStallGuard().forEffort(.high)
        XCTAssertEqual(guardrail.thinkingStallSeconds, 60)
        XCTAssertEqual(DesktopStallGuard().forEffort(.low).thinkingStallSeconds, 30)
        XCTAssertEqual(DesktopStallGuard().forEffort(.medium).thinkingStallSeconds, 30)
        XCTAssertEqual(DesktopStallGuard().forEffort(.high).stallSeconds, 8, "the limit before the first event stays")
        XCTAssertEqual(DesktopStallGuard(thinkingStallSeconds: 90).forEffort(.high).thinkingStallSeconds, 90, "never shorter than what was set")
    }

    func testAnOpenReasoningItemOpensTheThinkingWindowOnOpenAI() {
        var classifier = DesktopStallClassifier.openai
        func line(_ type: String, item: String) -> String {
            "data: {\"type\":\"\(type)\",\"item\":{\"type\":\"\(item)\"}}"
        }
        XCTAssertTrue(classifier.feed(line("response.output_item.added", item: "reasoning")))
        XCTAssertTrue(classifier.thinkingOpen)
        XCTAssertTrue(classifier.feed(line("response.output_item.done", item: "reasoning")))
        XCTAssertFalse(classifier.thinkingOpen)
        XCTAssertTrue(classifier.feed(line("response.output_item.added", item: "function_call")))
        XCTAssertFalse(classifier.thinkingOpen)
    }
}
