import Foundation

/// The per-model request settings of the desktop agent, in one pure place. Thinking never changes between the steps of a request, and
/// neither does the top-level effort: either change would write the prompt cache again. A change of effort (part BA) goes in with the
/// next message instead, in the form each provider offers for it, so the cached prefix keeps its bytes.
package enum DesktopModelOptions {
    /// What an Anthropic request sends besides the messages.
    package struct Anthropic: Equatable, Sendable {
        /// `output_config.effort`.
        package var effort: String
        /// `"disabled"` when the request sends `thinking: {type: disabled}`, nil when it sends no `thinking` field. Sonnet 5.5 answers
        /// 400 to `disabled`, so every model but Haiku 5 runs its default thinking.
        package var thinking: String?
    }

    /// What an OpenAI request sends besides the input.
    package struct OpenAI: Equatable, Sendable {
        /// `reasoning.effort`, or nil when the model takes no reasoning field.
        package var reasoningEffort: String?
    }

    /// `effort` is the level the task starts at (`desktopControl.agentEffort`).
    package static func anthropic(model: String, effort: DesktopEffortLevel = .low) -> Anthropic {
        Anthropic(effort: effort.rawValue, thinking: isHaiku5(model) ? "disabled" : nil)
    }

    /// The models the beta `mid-conversation-output-config-2026-07-01` lists: Sonnet 5.5, Opus 5.5 and 5, and the Fable and Mythos 5.x
    /// models. It answers 400 with thinking off, so Haiku 5 (which the helper runs with thinking off) is out, and so is any older model.
    package static func takesPerMessageEffort(anthropic model: String) -> Bool {
        guard !isHaiku5(model) else { return false }
        return ["claude-sonnet-5", "claude-opus-5", "claude-fable-5", "claude-mythos-5"].contains { prefix in
            model == prefix || model.hasPrefix(prefix + "-") || model.hasPrefix(prefix + ".")
        }
    }

    /// The `configuration_update` item is documented for supported GPT-6 and later models.
    package static func takesConfigurationUpdate(openAI model: String) -> Bool { model.hasPrefix("gpt-6") }

    /// Haiku 5 accepts thinking off at low effort, and that is its fastest setting. `claude-haiku-5` and `claude-haiku-5-...` count;
    /// `claude-haiku-50` and `my-claude-haiku-5` do not.
    package static func isHaiku5(_ model: String) -> Bool {
        model == "claude-haiku-5" || model.hasPrefix("claude-haiku-5-")
    }

    package static func openAI(model: String, effort: DesktopEffortLevel = .low) -> OpenAI {
        OpenAI(reasoningEffort: takesReasoning(model) ? effort.rawValue : nil)
    }

    /// `gpt-5...`, `gpt-6...` and the o-series (`o` followed by a digit). `omni-moderation` and `openchat` are not reasoning models.
    package static func takesReasoning(_ model: String) -> Bool {
        if model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") { return true }
        let characters = Array(model)
        return characters.count >= 2 && characters[0] == "o" && characters[1].isASCII && characters[1].isNumber
    }
}
