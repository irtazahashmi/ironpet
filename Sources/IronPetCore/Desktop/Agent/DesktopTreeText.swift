import Foundation

/// Gives each element the same id for a whole request. An element seen in an earlier tree keeps its number and new elements get new
/// ones, so ids the model sent in one turn still point at the same things after the window changed. The key is the element's own
/// fields and which of its twins it is, not its subtree, so a list does not renumber when one row changes.
package final class DesktopIdRegistry {
    private var ids: [String: Int] = [:]
    private var next = 1

    package init() {}

    package func id(for key: String) -> Int {
        if let known = ids[key] { return known }
        defer { next += 1 }
        ids[key] = next
        return next
    }
}

/// The trimmed, numbered tree the model reads. Ported from the Steer prototype: actionable elements and a few landmarks get a line
/// with an id, static text only when it adds something, and the lines are capped, because the tree is paid for on every turn.
package enum DesktopTreeText {
    package struct Item: Equatable {
        package var id: Int
        package var ref: String
        package var role: String
        package var label: String
        package var secure: Bool
    }

    package struct Rendered {
        package var text: String
        package var items: [Int: Item]
        package var lineCount: Int
    }

    static let actionable: Set<String> = ["Button", "Link", "TextField", "TextArea", "CheckBox", "RadioButton", "PopUpButton", "MenuButton",
                                          "ComboBox", "Slider", "MenuItem", "DisclosureTriangle", "Incrementor", "Row", "Cell", "Tab",
                                          "SearchField", "SegmentedControl", "ColorWell", "DateField"]
    static let context: Set<String> = ["StaticText", "Heading", "Image", "ScrollArea", "WebArea", "TabGroup", "Table", "Outline", "List", "Toolbar"]
    private static let leaves: Set<String> = ["StaticText", "TextField", "TextArea", "Button", "PopUpButton", "Image"]

    package static func render(_ tree: AXNode, app: String, window: String, registry: DesktopIdRegistry,
                               heading: String = "Frontmost app", maxLines: Int = 260, maxStatic: Int = 140) -> Rendered {
        var lines: [String] = []
        var items: [Int: Item] = [:]
        var twins: [String: Int] = [:]
        var staticCount = 0
        var truncated = false

        func walk(_ node: AXNode, indent: Int, parentLabel: String) {
            let role = node.role
            let subrole = node.subrole ?? ""
            let label = clip([node.title, node.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " - "), 90)
            var listed = false
            if lines.count < maxLines {
                let acts = actionable.contains(role) || subrole == "SearchField" || subrole == "TabButton"
                if acts || context.contains(role) {
                    var text = label
                    if role == "StaticText" || role == "Heading" { text = clip(node.value ?? label, 120) }
                    let skipText = role == "StaticText" && (text.isEmpty || text == parentLabel || staticCount > maxStatic)
                    let skipBare = !acts && text.isEmpty && !["ScrollArea", "WebArea", "TabGroup"].contains(role)
                    if !skipText, !skipBare {
                        if role == "StaticText" { staticCount += 1 }
                        let secure = node.isSecure
                        let value = secure ? nil : node.value
                        let base = [role, subrole, text, CaptureTree.isInput(node) ? "" : (value ?? "")].joined(separator: "\u{1}")
                        let seen = twins[base, default: 0]
                        twins[base] = seen + 1
                        let id = registry.id(for: "\(base)\u{1}\(seen)")
                        var line = String(repeating: " ", count: min(indent, 12)) + "[\(id)] " + shortRole(role, subrole)
                        if !text.isEmpty { line += " \"\(text)\"" }
                        if acts, let value, !value.isEmpty, value != label { line += " value=\"\(clip(value, 80))\"" }
                        if node.focused { line += " (focused)" }
                        lines.append(line)
                        items[id] = Item(id: id, ref: node.ref, role: secure ? "SecureTextField" : role, label: text, secure: secure)
                        listed = true
                    }
                }
            } else {
                truncated = true
            }
            if listed, leaves.contains(role) { return }
            for child in node.children {
                walk(child, indent: listed ? indent + 1 : indent, parentLabel: listed ? label : parentLabel)
            }
        }
        walk(tree, indent: 0, parentLabel: "")
        var head = "\(heading): \(app)"
        head += window.isEmpty ? "\n" : "\nWindow: \"\(window)\"\n"
        let text = lines.isEmpty
            ? head + "(no readable elements; take a screenshot if you need to see the window)"
            : head + lines.joined(separator: "\n") + (truncated ? "\n(tree trimmed)" : "")
        return Rendered(text: text, items: items, lineCount: lines.count)
    }

    static func shortRole(_ role: String, _ subrole: String) -> String {
        if subrole == "SearchField" { return "searchfield" }
        if subrole == "SecureTextField" { return "passwordfield" }
        if subrole == "TabButton" { return "tab" }
        return role.lowercased()
    }

    static func clip(_ text: String, _ count: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return one.count > count ? String(one.prefix(count)) + "…" : one
    }
}
