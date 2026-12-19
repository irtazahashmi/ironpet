import Foundation

/// The prompt the main agent receives for a request the desktop helper handed over. The first line says who sent it. The user's words
/// come next, quoted on their own lines and never changed. The helper's notes and the screen context follow in sections that say they
/// are not the user's words, so the agent answers what the user said and does not mistake the helper's text for it.
package enum DesktopHandoverPrompt {
    package static let marker = "[Handed over by ironpet's desktop helper]"

    package static func build(words: String, reason: String?, note: String?, selection: FrontSelection?) -> String {
        let pieces = words.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let said = pieces.count > 1 ? "These are the user's exact words, as transcribed, in the order said:" : "These are the user's exact words, as transcribed:"
        var lines = [marker, "The user said this aloud to the desktop helper. " + said] + pieces.map { "\"\($0)\"" }

        let notes = [("Why it handed over", present(reason)), ("Already done, do not repeat", present(note))].compactMap { label, value in
            value.map { "- \(label): \($0)" }
        }
        if !notes.isEmpty { lines += ["", "Helper notes (written by the helper, not the user):"] + notes }

        if let selection {
            lines += ["", "Screen context (not the user's words):"]
            if selection.hasText {
                lines += ["- Selected text in \(selection.sourceLabel):"] + FrontSelection.quotedLines(selection)
            } else {
                lines.append("- The user was looking at \(selection.sourceLabel). No text was selected.")
            }
        }
        lines += ["", "Answer what the user said."]
        return lines.joined(separator: "\n")
    }

    private static func present(_ text: String?) -> String? {
        let flat = text?.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat?.isEmpty == false ? flat : nil
    }
}
