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
                               heading: String = "Frontmost app", maxLines: Int = 260, maxStatic: Int = 140, maxPerContainer: Int = 40) -> Rendered {
        var lines: [String] = []
        var items: [Int: Item] = [:]
        var twins: [String: Int] = [:]
        var staticCount = 0
        var truncated = false
        var visited = 0
        /// Static texts listed so far under each container, so one container cannot use up the budget of the others.
        var perContainer: [Int: Int] = [:]

        func walk(_ node: AXNode, indent: Int, parentLabel: String, container: Int = 0, collapseNumbers: Bool = false) {
            visited += 1
            let me = visited
            let role = node.role
            let subrole = node.subrole ?? ""
            let label = clip([node.title, node.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " - "), 90)
            var listed = false
            if lines.count < maxLines {
                let acts = actionable.contains(role) || subrole == "SearchField" || subrole == "TabButton"
                if acts || context.contains(role) {
                    var text = label
                    if role == "StaticText" || role == "Heading" { text = clip(node.value ?? label, 120) }
                    // A grid of bare day numbers says nothing a label does not, and would use up the budget before the content.
                    let bareNumber = role == "StaticText" && collapseNumbers && isBareNumber(text)
                    let skipText = role == "StaticText" && (text.isEmpty || text == parentLabel || staticCount > maxStatic || bareNumber
                                                             || perContainer[container, default: 0] >= maxPerContainer)
                    // A text dropped for the cap is a text the model never sees, so the tree says it was trimmed.
                    if role == "StaticText", !text.isEmpty, !bareNumber, text != parentLabel, perContainer[container, default: 0] >= maxPerContainer { truncated = true }
                    let skipBare = !acts && text.isEmpty && !["ScrollArea", "WebArea", "TabGroup"].contains(role)
                    if !skipText, !skipBare {
                        if role == "StaticText" { staticCount += 1; perContainer[container, default: 0] += 1 }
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
            let numbers = node.children.filter { $0.role == "StaticText" && isBareNumber(clip($0.value ?? $0.title ?? "", 120)) }.count
            let collapse = numbers >= 7
            if collapse, lines.count < maxLines {
                lines.append(String(repeating: " ", count: min(indent + (listed ? 1 : 0), 12)) + "(\(numbers) bare numbers left out)")
            }
            for child in node.children {
                walk(child, indent: listed ? indent + 1 : indent, parentLabel: listed ? label : parentLabel, container: me, collapseNumbers: collapse)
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

    /// One or two digits and nothing else: a day of a month grid, a page number.
    static func isBareNumber(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 2 && text.allSatisfy(\.isNumber)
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
