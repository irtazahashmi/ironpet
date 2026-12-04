import Foundation

/// The kind of conversation a reply is for. The user picks it in the panel; each kind has its own tone prompt in Settings → Prompts.
package enum ReplyKind: String, CaseIterable, Equatable, Sendable {
    case standard
    case slack
    case email

    /// The prompt in Settings → Prompts that holds this kind's tone.
    package var promptId: String { "reply-tone-\(rawValue)" }

    package var label: String {
        switch self {
        case .standard: return "Default"
        case .slack: return "Slack"
        case .email: return "Email"
        }
    }
}
