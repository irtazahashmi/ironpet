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
        /// The element's other actions (see `extraActions`), such as "ShowMenu".
        package var actions: [String] = []
        /// A search field (role or subrole SearchField).
        package var search = false
    }

    package struct Rendered {
        package var text: String
        package var items: [Int: Item]
        package var lineCount: Int
    }

    static let actionable: Set<String> = ["Button", "Link", "TextField", "TextArea", "CheckBox", "RadioButton", "PopUpButton", "MenuButton",
                                          "ComboBox", "Slider", "MenuItem", "DisclosureTriangle", "Incrementor", "Row", "Cell", "Tab",
                                          "SearchField", "SegmentedControl", "ColorWell", "DateField", "DateTimeArea"]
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

        func walk(_ node: AXNode, indent: Int, parentLabel: String, container: Int = 0, collapseNumbers: Bool = false, dateName: String? = nil) {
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
                    // A date or time field has no name of its own. The label says what it is, and its value is the date or time.
                    if role == "DateTimeArea", text.isEmpty { text = dateName ?? "date or time" }
                    // A static text that takes a press or can be selected is a control in disguise (a day cell), so it is always listed.
                    let hot = role == "StaticText" && isHot(node)
                    // A grid of bare day numbers says nothing a label does not, and would use up the budget before the content.
                    let bareNumber = role == "StaticText" && !hot && collapseNumbers && isBareNumber(text)
                    let skipText = role == "StaticText" && (text.isEmpty || text == parentLabel || (!hot && staticCount > maxStatic) || bareNumber
                                                             || (!hot && perContainer[container, default: 0] >= maxPerContainer))
                    // A text dropped for the cap is a text the model never sees, so the tree says it was trimmed.
                    if role == "StaticText", !hot, !text.isEmpty, !bareNumber, text != parentLabel, perContainer[container, default: 0] >= maxPerContainer { truncated = true }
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
                        let extra = secure ? [] : extraActions(node.actions)
                        var hints: [String] = []
                        if hot { hints.append("actionable") }
                        if !extra.isEmpty { hints.append("actions: " + extra.joined(separator: ", ")) }
                        if !hints.isEmpty { line += " (" + hints.joined(separator: "; ") + ")" }
                        lines.append(line)
                        items[id] = Item(id: id, ref: node.ref, role: secure ? "SecureTextField" : role, label: text, secure: secure, actions: extra,
                                         search: role == "SearchField" || subrole == "SearchField")
                        listed = true
                    }
                }
            } else {
                truncated = true
            }
            if listed, leaves.contains(role) { return }
            let numbers = node.children.filter { $0.role == "StaticText" && !isHot($0) && isBareNumber(clip($0.value ?? $0.title ?? "", 120)) }.count
            let collapse = numbers >= 7
            if collapse, lines.count < maxLines {
                lines.append(String(repeating: " ", count: min(indent + (listed ? 1 : 0), 12)) + "(\(numbers) bare numbers left out)")
            }
            let dateNames = dateFieldNames(node.children)
            for (index, child) in node.children.enumerated() {
                walk(child, indent: listed ? indent + 1 : indent, parentLabel: listed ? label : parentLabel, container: me, collapseNumbers: collapse,
                     dateName: dateNames[index])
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

    /// The names of the unnamed date and time fields among one node's children (CHANGE58). A field says what it edits in `dateParts`
    /// ("date", "time"); without that, the first of two side by side is the date and the second the time. The static text that follows the
    /// fields, as the app wrote it without its colon, goes in front: Calendar's four read "Starts date", "Starts time", "Ends date", "Ends time".
    static func dateFieldNames(_ children: [AXNode]) -> [Int: String] {
        var names: [Int: String] = [:]
        var start = 0
        while start < children.count {
            guard children[start].role == "DateTimeArea" else { start += 1; continue }
            var end = start
            while end < children.count, children[end].role == "DateTimeArea" { end += 1 }
            let run = Array(start..<end).filter { (children[$0].title ?? "").isEmpty && (children[$0].description ?? "").isEmpty }
            var prefix = ""
            if end < children.count, children[end].role == "StaticText" {
                prefix = (children[end].value ?? children[end].title ?? "").trimmingCharacters(in: .whitespaces)
                while prefix.hasSuffix(":") { prefix.removeLast() }
                prefix = prefix.trimmingCharacters(in: .whitespaces)
            }
            for (place, index) in run.enumerated() {
                var part = children[index].dateParts
                if part == nil, run.count == 2 { part = place == 0 ? "date" : "time" }
                names[index] = (prefix.isEmpty ? "" : prefix + " ") + (part ?? "date or time")
            }
            start = end
        }
        return names
    }

    /// Whether the service reads this element's actions: an element the tree may list, and a static text that has a name.
    package static func wantsActions(_ node: AXNode) -> Bool {
        if node.role == "StaticText" { return !(node.value ?? node.title ?? "").isEmpty }
        return actionable.contains(node.role) || node.subrole == "SearchField" || node.subrole == "TabButton"
    }

    /// A static text that has a press action or can be selected.
    static func isHot(_ node: AXNode) -> Bool { node.selectable || node.actions.contains("Press") }

    /// The name inside a custom action ("Name:Delete\nTarget:0x1\nSelector:(null)" gives "Delete"), or nil for a standard action.
    package static func customActionName(_ raw: String) -> String? {
        let bare = raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw
        guard bare.hasPrefix("Name:") else { return nil }
        return String(bare.dropFirst(5).prefix { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
    }

    /// Actions worth telling the model about: not the ones `press` already uses, not the ones about windows or hidden controls, and for
    /// a web page's own actions only their names. Names without the `AX` prefix, at most four.
    static func extraActions(_ actions: [String]) -> [String] {
        let plain: Set<String> = ["Press", "Confirm", "Pick", "Open", "Raise", "ShowAlternateUI", "ShowDefaultUI", "ScrollToVisible"]
        var out: [String] = []
        for raw in actions {
            var name = raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw
            if let custom = customActionName(name) { name = custom }
            name = clip(name, 24)
            if name.isEmpty || plain.contains(name) || out.contains(name) { continue }
            out.append(name)
            if out.count == 4 { break }
        }
        return out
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
