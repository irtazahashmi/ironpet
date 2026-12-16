import Foundation

/// The agents the onboarding Agent step offers: the ones found on this Mac first, Claude Code (installable for Claude
/// subscriptions when not yet installed) and the built-in agent after them, and the remaining missing agents last, greyed out.
package struct OnboardingAgentList: Equatable {
    /// Agents the step names even when they are missing, in the order it lists them.
    package static let featured = ["claude", "codex", "gemini", "cursor"]

    /// Installed agents, `featured` ones first, then the rest in catalog order.
    package let detected: [ACPAgent]
    /// Claude Code when not yet installed on this Mac, offered as a one-click install + Claude subscription sign-in option.
    package let claudeInstallable: ACPAgent?
    /// True when Claude Desktop (`/Applications/Claude.app`) is installed on this Mac.
    package let hasClaudeDesktop: Bool
    package let builtin: ACPAgent
    /// The `featured` agents that were not found and are not offered for one-click install.
    package let missing: [ACPAgent]

    /// `installed` is what `ACPProbe.installed` returned. The built-in agent in it is ignored: it is always offered, and it is
    /// never "detected".
    package init(installed: [ACPAgent], catalog: [ACPAgent] = AgentCatalog.all, hasClaudeDesktop: Bool = ClaudeAgent.hasClaudeDesktop) {
        let found = installed.filter { !$0.builtin }
        let rank = { (agent: ACPAgent) in Self.featured.firstIndex(of: agent.id) ?? Self.featured.count }
        let catalogOrder = { (agent: ACPAgent) in catalog.firstIndex { $0.id == agent.id } ?? Int.max }
        detected = found.sorted { (rank($0), catalogOrder($0)) < (rank($1), catalogOrder($1)) }
        self.hasClaudeDesktop = hasClaudeDesktop
        claudeInstallable = found.contains { $0.id == ClaudeAgent.id } ? nil : catalog.first { $0.id == ClaudeAgent.id }
        builtin = catalog.first { $0.builtin } ?? BuiltinAgent.agent
        missing = Self.featured
            .compactMap { id in catalog.first { $0.id == id } }
            .filter { agent in agent.id != ClaudeAgent.id && !found.contains { $0.id == agent.id } }
    }

    /// The agent that starts selected: the first installed agent, else Claude Code when Claude Desktop is present, else the built-in agent.
    package var preselected: ACPAgent {
        if let first = detected.first { return first }
        if hasClaudeDesktop, let claudeInstallable { return claudeInstallable }
        return builtin
    }

    package var hasDetected: Bool { !detected.isEmpty }

    /// What the pet says above the list.
    package var petLine: String {
        guard let first = detected.first else {
            if hasClaudeDesktop, claudeInstallable != nil {
                return "I see you have Claude Desktop! I can set up Claude Code and sign you in with the same Claude subscription — no API key needed."
            }
            return "I didn't find an AI agent on this Mac, and that's fine. Sign in with a Claude subscription or bring an API key with my built-in agent."
        }
        let names = detected.map(\.name)
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return "You already have \(list). I'll use \(first.name) unless you pick another."
    }
}

/// The models a chosen agent offers, as the model screen sees them.
package enum OnboardingModelList: Equatable {
    case loading
    case loaded([ChatModel])
    /// The agent could not start, needs a sign-in or listed nothing. The screen offers "Default" and says the list fills in later.
    case unavailable

    package var models: [ChatModel] {
        if case .loaded(let models) = self { return models }
        return []
    }
}

/// What the Agent step records: the chat agent and its model, and the agent and model that write meeting summaries.
/// A nil model is the agent's own default.
package struct OnboardingAgentChoice: Equatable {
    package var agent: ACPAgent
    package var chatModel: String?
    package var summaryModel: String?

    package init(agent: ACPAgent, chatModel: String? = nil, summaryModel: String? = nil) {
        self.agent = agent
        self.chatModel = chatModel
        self.summaryModel = summaryModel
    }

    /// "Use the agent's default for both".
    package mutating func useDefaults() {
        chatModel = nil
        summaryModel = nil
    }

    /// Picked models the agent no longer lists are dropped, so a list that loads late cannot leave a stale id behind.
    package mutating func keep(only models: [ChatModel]) {
        if let chatModel, !models.contains(where: { $0.id == chatModel }) { self.chatModel = nil }
        if let summaryModel, !models.contains(where: { $0.id == summaryModel }) { self.summaryModel = nil }
    }

    /// Writes the choice to the settings Settings shows. The chat agent and model go through the chat; the summary agent and model
    /// are `meetings.summaryAgent` and `meetings.summaryModel`, which meeting summaries read.
    @MainActor
    package func save(setChatAgent: (String) async throws -> Void, setChatModel: (String?) async -> Void,
                      updateConfig: ((inout Config) -> Void) -> Void) async throws {
        try await setChatAgent(agent.id)
        await setChatModel(chatModel)
        updateConfig { config in
            config.meetings.summaryAgent = agent.id
            config.meetings.summaryModel = summaryModel
        }
    }

    /// The line the ready screen shows for the step, such as "Claude Code · Sonnet 4.5, summaries on Haiku 4.5".
    package func answer(models: [ChatModel]) -> String {
        let name = { (id: String?) in id.map { id in models.first { $0.id == id }?.name ?? id } }
        switch (name(chatModel), name(summaryModel)) {
        case (nil, nil): return "\(agent.name) · default models"
        case (let chat?, let summary?) where chat == summary: return "\(agent.name) · \(chat)"
        case (let chat?, let summary?): return "\(agent.name) · \(chat), summaries on \(summary)"
        case (let chat?, nil): return "\(agent.name) · \(chat)"
        case (nil, let summary?): return "\(agent.name) · summaries on \(summary)"
        }
    }
}

extension OnboardingModelList {
    /// Reads an agent's models through `fetch`. A fetch that fails or returns nothing is `unavailable`, never an error screen.
    /// An entry the agent lists as its default (Claude Code's `default`) is dropped, because the picker already has one Default
    /// that saves no model.
    package static func load(for agent: ACPAgent, fetch: (ACPAgent) async -> [ChatModel]?) async -> OnboardingModelList {
        let models = (await fetch(agent) ?? []).filter { $0.id.lowercased() != "default" }
        guard !models.isEmpty else { return .unavailable }
        return .loaded(models)
    }
}
