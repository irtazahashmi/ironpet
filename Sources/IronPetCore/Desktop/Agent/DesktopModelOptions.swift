import Foundation

/// The per-model request settings of the desktop agent, in one pure place. Thinking and effort never change between the steps of a
/// request: either change would write the prompt cache again.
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

    package static func anthropic(model: String) -> Anthropic {
        Anthropic(effort: "low", thinking: isHaiku5(model) ? "disabled" : nil)
    }

    /// Haiku 5 accepts thinking off at low effort, and that is its fastest setting. `claude-haiku-5` and `claude-haiku-5-...` count;
    /// `claude-haiku-50` and `my-claude-haiku-5` do not.
    package static func isHaiku5(_ model: String) -> Bool {
        model == "claude-haiku-5" || model.hasPrefix("claude-haiku-5-")
    }

    package static func openAI(model: String) -> OpenAI {
        OpenAI(reasoningEffort: takesReasoning(model) ? "low" : nil)
    }

    /// `gpt-5...`, `gpt-6...` and the o-series (`o` followed by a digit). `omni-moderation` and `openchat` are not reasoning models.
    package static func takesReasoning(_ model: String) -> Bool {
        if model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") { return true }
        let characters = Array(model)
        return characters.count >= 2 && characters[0] == "o" && characters[1].isASCII && characters[1].isNumber
    }
}
