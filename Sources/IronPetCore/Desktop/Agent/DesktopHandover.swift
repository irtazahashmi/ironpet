import Foundation

/// What `hand_over` takes along besides the user's words.
package enum DesktopHandoverWith: String, Equatable, Sendable {
    case window, selection, picture

    package init(argument: Any?) {
        let text = (argument as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = DesktopHandoverWith(rawValue: text) ?? .window
    }
}

/// What the front window gave a handed-over request. Every part has passed the privacy rules, the password rule and `deps.clean`.
package struct DesktopHandoverContext: Equatable, Sendable {
    package var app: String
    package var title: String?
    /// The selected text, cleaned and cut to `FrontSelection.limit`. Nil when nothing was asked for or selected.
    package var selectedText: String?
    package var trimmed: Bool
    /// A PNG of that window, never of a display.
    package var picture: Data?

    package init(app: String, title: String? = nil, selectedText: String? = nil, trimmed: Bool = false, picture: Data? = nil) {
        self.app = app
        self.title = title
        self.selectedText = selectedText
        self.trimmed = trimmed
        self.picture = picture
    }

    /// The chip and the prompt line of the chat message, with what already ran while the user spoke.
    package func selection(note: String?) -> FrontSelection? {
        FrontSelection.handover(text: selectedText, appName: app, windowTitle: title, note: note)
    }
}

/// A request for the main agent: the user's words, as said, and the context when the window allows one.
package struct DesktopHandoverRequest: Equatable, Sendable {
    package var words: String
    package var context: DesktopHandoverContext?
    /// The actions that already ran, so the main agent does not repeat them. Nil when none did.
    package var note: String?
    /// The helper's one-line reason for handing over. Nil when it gave none.
    package var reason: String?

    package init(words: String, context: DesktopHandoverContext? = nil, note: String? = nil, reason: String? = nil) {
        self.words = words
        self.context = context
        self.note = note
        self.reason = reason
    }
}

package enum DesktopHandoverResult: Equatable, Sendable {
    case passed
    case failed(String)

    /// How the chat took the message. A busy chat that queues it, or a job that takes it, still has the request.
    package init(_ outcome: ChatSendOutcome, name: String) {
        switch outcome {
        case .sent, .queued, .toJob: self = .passed
        case .needsFolder: self = .failed("\(name) has no folder yet. The user picks one in the chat, and the words wait in the chat input.")
        case .ignored: self = .failed("\(name) could not take the request right now.")
        }
    }
}
