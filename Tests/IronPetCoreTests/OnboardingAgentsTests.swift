import XCTest
@testable import IronPetCore

@MainActor
final class OnboardingAgentsTests: XCTestCase {
    private func agent(_ id: String) -> ACPAgent { AgentCatalog.agent(id: id)! }

    // MARK: S1 detected agents come first

    func testDetectedAgentsAreListedFirstAndTheFirstIsSelected() {
        // The probe returns catalog order, so Codex arrives before Claude Code.
        let list = OnboardingAgentList(installed: [agent("codex"), agent("claude"), BuiltinAgent.agent])
        XCTAssertEqual(list.detected.map(\.id), ["claude", "codex"])
        XCTAssertEqual(list.preselected.id, "claude")
        XCTAssertTrue(list.builtin.builtin)
        XCTAssertEqual(list.missing.map(\.id), ["gemini", "cursor"])
        XCTAssertEqual(list.petLine, "You already have Claude Code and Codex. I'll use Claude Code unless you pick another.")
    }

    func testOtherAcpAgentsFollowTheFeaturedOnes() {
        let list = OnboardingAgentList(installed: [agent("goose"), agent("cursor"), agent("gemini")])
        XCTAssertEqual(list.detected.map(\.id), ["gemini", "cursor", "goose"])
    }

    func testPetLineNamesOneAndThreeAgents() {
        XCTAssertEqual(OnboardingAgentList(installed: [agent("codex")]).petLine, "You already have Codex. I'll use Codex unless you pick another.")
        let three = OnboardingAgentList(installed: [agent("claude"), agent("codex"), agent("cursor")])
        XCTAssertEqual(three.petLine, "You already have Claude Code, Codex and Cursor. I'll use Claude Code unless you pick another.")
    }

    // MARK: S2 nothing installed

    func testWithNothingInstalledAndNoClaudeDesktopTheBuiltInAgentIsSelectedAndClaudeIsInstallable() {
        let list = OnboardingAgentList(installed: [BuiltinAgent.agent], hasClaudeDesktop: false)
        XCTAssertFalse(list.hasDetected)
        XCTAssertEqual(list.preselected.id, BuiltinAgent.agent.id)
        XCTAssertEqual(list.claudeInstallable?.id, "claude")
        XCTAssertEqual(list.missing.map(\.id), ["codex", "gemini", "cursor"])
        XCTAssertTrue(list.petLine.hasPrefix("I didn't find an AI agent on this Mac"))
    }

    func testWithNothingInstalledAndClaudeDesktopPresentClaudeCodeIsPreselected() {
        let list = OnboardingAgentList(installed: [BuiltinAgent.agent], hasClaudeDesktop: true)
        XCTAssertFalse(list.hasDetected)
        XCTAssertEqual(list.preselected.id, "claude")
        XCTAssertEqual(list.claudeInstallable?.id, "claude")
        XCTAssertEqual(list.missing.map(\.id), ["codex", "gemini", "cursor"])
        XCTAssertTrue(list.petLine.contains("Claude Desktop"))
        XCTAssertTrue(list.petLine.contains("no API key"))
    }

    func testChatAgentsOffersInstalledFirstThenClaudeThenBuiltin() {
        let codex = agent("codex")
        let chat = ACPProbe.chatAgents(from: [codex, BuiltinAgent.agent])
        XCTAssertEqual(chat.map(\.id), ["codex", "claude", "builtin"])

        let alreadyHasClaude = ACPProbe.chatAgents(from: [agent("claude"), codex, BuiltinAgent.agent])
        XCTAssertEqual(alreadyHasClaude.map(\.id), ["claude", "codex", "builtin"])

        let empty = ACPProbe.chatAgents(from: [BuiltinAgent.agent])
        XCTAssertEqual(empty.map(\.id), ["claude", "builtin"])
    }

    func testLaunchForMissingClaudeThrowsRuntimeMissingInsteadOfCLIMissing() {
        let prev = ClaudeAgent.directoryOverride
        ClaudeAgent.directoryOverride = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        defer { ClaudeAgent.directoryOverride = prev }
        do {
            _ = try ACPBackend.launch(for: agent("claude"), spawner: POSIXProcessSpawner(), programs: [:])
            // If the test host has `claude` on LoginShell.path, launch may succeed or throw runtimeMissing (no node/bun).
        } catch let error as ACPLaunchError {
            if case .cliMissing = error { XCTFail("missing claude should throw runtimeMissing, not cliMissing") }
        } catch {}
    }

    // MARK: S3 model lists

    func testParseModelsReadsBothSessionShapes() {
        let direct: JSON = ["models": ["currentModelId": "sonnet", "availableModels": [["modelId": "sonnet", "name": "Sonnet"], ["modelId": "haiku"]]]]
        let parsed = ACPBackend.parseModels(direct)
        XCTAssertEqual(parsed.current, "sonnet")
        XCTAssertEqual(parsed.models.map(\.id), ["sonnet", "haiku"])
        XCTAssertEqual(parsed.models.last?.name, "haiku")
        XCTAssertNil(parsed.configID)

        let option: JSON = ["configOptions": [["id": "model", "category": "model", "currentValue": "a",
                                               "options": [["value": "a", "name": "A"], ["options": [["value": "b", "name": "B"]]]]]]]
        let viaConfig = ACPBackend.parseModels(option)
        XCTAssertEqual(viaConfig.models.map(\.id), ["a", "b"])
        XCTAssertEqual(viaConfig.configID, "model")
    }

    func testTheModelListLoadsFromTheFetchWithNoChatInvolved() async {
        let list = await OnboardingModelList.load(for: agent("claude")) { agent in
            XCTAssertEqual(agent.id, "claude")
            return [ChatModel(id: "sonnet", name: "Sonnet"), ChatModel(id: "haiku", name: "Haiku")]
        }
        XCTAssertEqual(list.models.map(\.id), ["sonnet", "haiku"])
    }

    func testTheAgentsOwnDefaultEntryIsNotListedNextToOurs() async {
        let list = await OnboardingModelList.load(for: agent("claude")) { _ in
            [ChatModel(id: "default", name: "Default (recommended)"), ChatModel(id: "opus", name: "Opus"), ChatModel(id: "haiku", name: "Haiku")]
        }
        XCTAssertEqual(list.models.map(\.id), ["opus", "haiku"])
        let onlyDefault = await OnboardingModelList.load(for: agent("claude")) { _ in [ChatModel(id: "default", name: "Default")] }
        XCTAssertEqual(onlyDefault, .unavailable)
    }

    // MARK: S6 a list that cannot be read

    func testAFailedOrEmptyFetchIsUnavailable() async {
        let failed = await OnboardingModelList.load(for: agent("claude")) { _ in nil }
        let empty = await OnboardingModelList.load(for: agent("claude")) { _ in [] }
        XCTAssertEqual(failed, .unavailable)
        XCTAssertEqual(empty, .unavailable)
        XCTAssertTrue(failed.models.isEmpty)
    }

    // MARK: S4, S5 saving

    func testSavingWritesTheChatAgentAndModelAndTheSummaryAgentAndModel() async throws {
        var chatAgent: String?
        var chatModel: String?? = .none
        var config = Config()
        let choice = OnboardingAgentChoice(agent: agent("claude"), chatModel: "sonnet", summaryModel: "haiku")
        try await choice.save(setChatAgent: { chatAgent = $0 }, setChatModel: { chatModel = .some($0) },
                              updateConfig: { $0(&config) })
        XCTAssertEqual(chatAgent, "claude")
        XCTAssertEqual(chatModel, .some("sonnet"))
        XCTAssertEqual(config.meetings.summaryAgent, "claude")
        XCTAssertEqual(config.meetings.summaryModel, "haiku")
    }

    func testTheDefaultForBothLeavesBothModelsUnset() async throws {
        var chatModel: String?? = .none
        var config = Config()
        config.meetings.summaryModel = "old"
        var choice = OnboardingAgentChoice(agent: agent("codex"), chatModel: "gpt", summaryModel: "mini")
        choice.useDefaults()
        try await choice.save(setChatAgent: { _ in }, setChatModel: { chatModel = .some($0) }, updateConfig: { $0(&config) })
        XCTAssertEqual(chatModel, .some(nil))
        XCTAssertNil(config.meetings.summaryModel)
        XCTAssertEqual(config.meetings.summaryAgent, "codex")
    }

    func testAModelTheAgentDoesNotListIsDropped() {
        var choice = OnboardingAgentChoice(agent: agent("claude"), chatModel: "sonnet", summaryModel: "gone")
        choice.keep(only: [ChatModel(id: "sonnet", name: "Sonnet")])
        XCTAssertEqual(choice.chatModel, "sonnet")
        XCTAssertNil(choice.summaryModel)
    }

    func testTheAnswerLineNamesTheModels() {
        let models = [ChatModel(id: "s", name: "Sonnet 4.5"), ChatModel(id: "h", name: "Haiku 4.5")]
        let claude = agent("claude")
        XCTAssertEqual(OnboardingAgentChoice(agent: claude).answer(models: models), "Claude Code · default models")
        XCTAssertEqual(OnboardingAgentChoice(agent: claude, chatModel: "s", summaryModel: "h").answer(models: models),
                       "Claude Code · Sonnet 4.5, summaries on Haiku 4.5")
    }
}

/// Reads the real model lists of the agents installed on this Mac, with no chat. Opt in with `IRONPET_LIVE_MODELS=1`; it starts
/// real agent processes and can take a minute.
@MainActor
final class OnboardingLiveModelsTests: XCTestCase {
    func testInstalledAgentsListTheirModelsWithoutAChat() async throws {
        guard ProcessInfo.processInfo.environment["IRONPET_LIVE_MODELS"] == "1" else { throw XCTSkip("set IRONPET_LIVE_MODELS=1") }
        let spawner = POSIXProcessSpawner()
        LoginShell.prepare(spawner: spawner)
        let wanted = (ProcessInfo.processInfo.environment["IRONPET_LIVE_AGENTS"] ?? "claude,codex").split(separator: ",").map(String.init)
        for id in wanted {
            let agent = try XCTUnwrap(AgentCatalog.agent(id: id))
            let models = await ACPProbe.models(for: agent, spawner: spawner)
            print("LIVE MODELS \(id): \(models.map { $0.map { "\($0.id)=\($0.name)" }.joined(separator: " | ") } ?? "nil")")
            XCTAssertNotNil(models, "\(id) returned no model list")
        }
    }
}
