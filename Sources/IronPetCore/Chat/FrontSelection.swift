import Foundation

/// Text selected in another app when the chat opened, waiting to go with the next send as context.
package struct FrontSelection: Codable, Equatable, Sendable {
    package init(text: String, appName: String, windowTitle: String? = nil, trimmed: Bool = false, note: String? = nil) {
        self.text = text
        self.appName = appName
        self.windowTitle = windowTitle
        self.trimmed = trimmed
        self.note = note
    }

    /// Most characters of the selection that reach the agent.
    package static let limit = 8_000

    package var text: String
    package var appName: String
    /// The frontmost window's title when known.
    package var windowTitle: String?
    /// True when `text` was cut to `limit`.
    package var trimmed: Bool
    /// What already ran while the user spoke ("opened Safari"), for a request the desktop agent handed over, so the main agent does not
    /// repeat it. Nil for a selection the user made. Messages saved before this existed have none.
    package var note: String?

    /// The desktop agent handed a request over with only the window it looked at: no text was selected.
    package var hasText: Bool { !text.isEmpty }

    /// Source label shown on the chip and in the agent prompt, for example `Notes — Shopping`.
    package var sourceLabel: String {
        let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return "\(appName) — \(title)" }
        return appName
    }

    /// Builds a selection from raw AX text, or nil when empty after trimming.
    package static func make(text: String, appName: String, windowTitle: String?) -> FrontSelection? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let window = (title?.isEmpty == false) ? title : nil
        if cleaned.count > limit {
            return FrontSelection(text: String(cleaned.prefix(limit)), appName: name, windowTitle: window, trimmed: true)
        }
        return FrontSelection(text: cleaned, appName: name, windowTitle: window, trimmed: false)
    }

    /// What a handed-over request carries: the app and the window title, the selected text when there is some (cut like any selection),
    /// and what already ran. `make` stays nil for an empty selection, so only this factory builds one with no text.
    package static func handover(text: String?, appName: String, windowTitle: String?, note: String?) -> FrontSelection? {
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let window = (title?.isEmpty == false) ? title : nil
        let said = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let done = (said?.isEmpty == false) ? said : nil
        if let text, var selection = make(text: text, appName: name, windowTitle: window) {
            selection.note = done
            return selection
        }
        return FrontSelection(text: "", appName: name, windowTitle: window, trimmed: false, note: done)
    }

    /// The selected text with each line prefixed "> ", and the cut notice when it was longer than `limit`.
    package static func quotedLines(_ selection: FrontSelection) -> [String] {
        let note = selection.trimmed ? "\n[The selection was cut here. It was longer than \(limit) characters.]" : ""
        return (selection.text + note).components(separatedBy: "\n").map { "> " + $0 }
    }

    /// The prompt the agent receives: the selection quoted from the source app, then the user's text.
    package static func prompt(_ selection: FrontSelection, text: String) -> String {
        let done = selection.note.map { "\n\n[Already done while the user spoke, do not repeat it: \($0)]" } ?? ""
        guard selection.hasText else { return "The user was looking at \(selection.sourceLabel).\(done)\n\n\(text)" }
        let quoted = quotedLines(selection).joined(separator: "\n")
        return "> From \(selection.sourceLabel):\n\(quoted)\(done)\n\n\(text)"
    }
}
