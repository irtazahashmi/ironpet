import Foundation

/// Where the desktop agent's model comes from.
package enum DesktopAgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The Anthropic Messages API with the key picked in Settings (the built-in agent's key when none is picked).
    case anthropic
    /// The OpenAI Responses API with the OpenAI key from the same place.
    case openai
    /// The ChatGPT plan, through the Codex CLI the user signed in to with `codex login`.
    case chatgpt

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .anthropic: return "Anthropic API key"
        case .openai: return "OpenAI API key"
        case .chatgpt: return "ChatGPT plan"
        }
    }

    /// The model used when Settings leaves the model blank. Empty for the ChatGPT plan: Codex picks its own default.
    package var defaultModel: String {
        switch self {
        case .anthropic: return AnthropicDesktopProvider.defaultModel
        case .openai: return OpenAIDesktopProvider.defaultModel
        case .chatgpt: return ""
        }
    }

    /// What the model field of Settings shows as its placeholder.
    package var modelPlaceholder: String { defaultModel.isEmpty ? "Codex default" : defaultModel }
}

/// Builds the desktop agent's model from the Settings choice. The keys come from the Keychain through `BuiltinAgentKeys`, and a
/// missing key or CLI gives a sentence for the pill instead of a provider, so no request is sent.
package struct DesktopProviders: Sendable {
    package enum Choice: @unchecked Sendable {
        case ready(DesktopModelProvider)
        /// What is missing and where to set it.
        case missing(String)
    }

    package static let missingAnthropicKey = "There is no Anthropic key. Add one in Settings, under the built-in agent."
    package static let missingOpenAIKey = "There is no OpenAI key. Add one in Settings, under the built-in agent."
    package static let missingCodex = "The Codex CLI is not installed. Install it and run codex login, then pick ChatGPT plan in Settings, Desktop agent."

    private let keys: BuiltinAgentKeys
    private let transport: DesktopModelTransport
    private let codex: DesktopCodexServer?

    /// `codex` is the one long-lived app-server connection the ChatGPT plan uses. Nil leaves that choice unavailable.
    package init(keys: BuiltinAgentKeys, transport: DesktopModelTransport, codex: DesktopCodexServer?) {
        self.keys = keys
        self.transport = transport
        self.codex = codex
    }

    package func resolve(_ settings: Config.DesktopControl) -> Choice {
        let model = settings.effectiveAgentModel
        let effort = min(settings.agentEffort, settings.agentEffortMax)
        switch settings.agentProvider {
        case .anthropic:
            guard hasKey(.anthropic) else { return .missing(Self.missingAnthropicKey) }
            let keys = keys
            return .ready(AnthropicDesktopProvider(model: model, key: { keys.desktopKey(.anthropic) }, transport: transport, reporter: DesktopUsageReporter.live, effort: effort))
        case .openai:
            guard hasKey(.openai) else { return .missing(Self.missingOpenAIKey) }
            let keys = keys
            return .ready(OpenAIDesktopProvider(model: model, key: { keys.desktopKey(.openai) }, transport: transport, reporter: DesktopUsageReporter.live, effort: effort))
        case .chatgpt:
            guard let codex, codex.isInstalled else { return .missing(Self.missingCodex) }
            return .ready(CodexDesktopProvider(model: model, server: codex, reporter: DesktopUsageReporter.live, effort: effort))
        }
    }

    private func hasKey(_ provider: BuiltinAgentProvider) -> Bool {
        keys.desktopKey(provider).map { !$0.isEmpty } ?? false
    }
}

extension BuiltinAgentKeys {
    /// The key the desktop agent uses for `provider`: the one picked in its own settings, else the built-in agent's key for it.
    package func desktopKey(_ provider: BuiltinAgentProvider) -> String? {
        registry?.selectedValue(for: .desktopAgent) ?? load(provider)
    }
}
