import Foundation

/// Marks a user message as handed over by the desktop helper. The message text is still the user's own words, as transcribed. The
/// helper's reason and what already ran travel here, and `DesktopHandoverPrompt` puts them in the prompt the agent receives.
package struct ChatHandover: Codable, Equatable, Sendable {
    package init(reason: String? = nil, note: String? = nil) {
        self.reason = reason
        self.note = note
    }

    /// Why the helper handed the request over, on one line. Nil when it gave none.
    package var reason: String?
    /// The actions that already ran while the user spoke ("opened Safari"), so the agent does not repeat them.
    package var note: String?
}
