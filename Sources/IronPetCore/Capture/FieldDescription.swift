import Foundation

/// What Accessibility says about the focused field, as plain strings. The prompt shows it to the agent, which infers from it what the
/// user would type there. Roles are as `AXNode` keeps them, without the "AX" prefix.
package struct FieldDescription: Equatable, Sendable {
    package var role: String
    package var subrole: String?
    /// The accessible name (`AXDescription`, or the text of the label element the field points to).
    package var label: String?
    package var placeholder: String?
    package var title: String?
    package var help: String?
    /// The nearest text before the field in the window: a heading or a label.
    package var nearby: String?
    package var text: String?
    package var selection: String?

    package init(role: String, subrole: String? = nil, label: String? = nil, placeholder: String? = nil, title: String? = nil,
                 help: String? = nil, nearby: String? = nil, text: String? = nil, selection: String? = nil) {
        self.role = role
        self.subrole = subrole
        self.label = label
        self.placeholder = placeholder
        self.title = title
        self.help = help
        self.nearby = nearby
        self.text = text
        self.selection = selection
    }

    /// A search field, a single-line text field or a combo box takes one short line. A text area does not.
    package var isShort: Bool {
        if subrole == "SearchField" { return true }
        return role == "TextField" || role == "ComboBox"
    }

    /// The lines of the prompt block, without the block's own heading. Empty parts are left out.
    package var lines: [String] {
        func clip(_ text: String?, _ limit: Int = 300) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text.count > limit ? String(text.prefix(limit)) + "..." : text
        }
        var kind = role
        if let subrole, !subrole.isEmpty { kind += " (\(subrole))" }
        var lines = ["Kind: \(kind)\(isShort ? ", single line" : ", multi-line")"]
        for (name, value) in [("Label", label), ("Placeholder", placeholder), ("Title", title), ("Help", help),
                              ("Nearest text before it", nearby), ("Current text", text), ("Selected text", selection)] {
            if let value = clip(value) { lines.append("\(name): \(value)") }
        }
        return lines
    }
}
