import Foundation

/// Refuses a drag, or a click at a point, that the task already made once with no effect. A model that sees "no effect" and tries the same
/// drag again gets the same nothing, so the repeat is refused as a tool error that names the other ways.
///
/// The guard lifts when the screen changed since (another action moved something) or when the user spoke: he may have fixed the cause.
///
/// A menu command that was pressed once is refused the second time until the user speaks, whatever the screen did. Menu commands often
/// show nothing (Edit > Mark Done changes a counter the window does not draw), and opening the menu again changes the screen, so the
/// no-effect rule never fires on them.
package struct DesktopRepeatGuard {
    /// Two points are the same place within this many pixels of the screen picture.
    package static let slack = 8.0
    package static let dragRefusal = "The same drag already had no effect. Do not repeat it: try another way, such as opening the item and changing it in its editor, an element action or a menu, or tell the user you could not."
    package static let clickRefusal = "The same click already had no effect. Do not repeat it: try another way, such as opening the item and changing it in its editor, an element action or a menu, or tell the user you could not."

    /// How many times the same key presses may change nothing before the next try is refused.
    package static let keyTries = 2
    package static let keyRefusal = "The same key presses already changed nothing on the screen. Do not repeat them: the focus may be elsewhere. Click the list or the area first, try another key, or scroll with the scroll tool, or tell the user you could not."
    package static let scrollRefusal = "The same scroll already changed nothing on the screen. Do not repeat it: try another way, such as a key press after clicking the list, a scroll area id, or a search field, or tell the user you could not."

    package static let menuRefusal = "This menu command was already pressed once in this request and the press went through. Menu commands often show no change on screen, so do not press it again. Call done, or tell the user what you did."

    private enum Spot: Equatable {
        case keys(String)
        case scroll(String)
        case drag(from: DesktopPoint, to: DesktopPoint, path: [DesktopPoint])
        case ids(from: Int, to: Int)
        case click(DesktopPoint)
    }

    private var failed: [Spot] = []
    /// Menu commands pressed in this request: the item's name and, for a click by pixel, where it landed.
    private var menuCommands: [(name: String, point: DesktopPoint?)] = []

    package init() {}

    private static func close(_ a: DesktopPoint, _ b: DesktopPoint) -> Bool {
        abs(a.x - b.x) <= slack && abs(a.y - b.y) <= slack
    }

    private static func matches(_ a: Spot, _ b: Spot) -> Bool {
        switch (a, b) {
        case (.drag(let f1, let t1, let p1), .drag(let f2, let t2, let p2)):
            // Two freehand paths are the same drag only when every point is within the slack.
            return close(f1, f2) && close(t1, t2) && p1.count == p2.count && zip(p1, p2).allSatisfy { close($0, $1) }
        case (.ids(let f1, let t1), .ids(let f2, let t2)): return f1 == f2 && t1 == t2
        case (.click(let p1), .click(let p2)): return close(p1, p2)
        case (.keys(let k1), .keys(let k2)): return k1 == k2
        case (.scroll(let s1), .scroll(let s2)): return s1 == s2
        default: return false
        }
    }

    private static func point(_ call: DesktopToolCall, _ x: String, _ y: String) -> DesktopPoint? {
        guard let px = DesktopToolCall.number(call.args[x]), let py = DesktopToolCall.number(call.args[y]) else { return nil }
        return DesktopPoint(x: px, y: py)
    }

    /// The `path` of a drag as points; nothing for a straight drag.
    private static func pathPoints(_ call: DesktopToolCall) -> [DesktopPoint] {
        guard let list = call.args["path"] as? [Any] else { return [] }
        return list.compactMap { item in
            guard let pair = item as? [Any], pair.count == 2, let x = DesktopToolCall.number(pair[0]), let y = DesktopToolCall.number(pair[1]) else { return nil }
            return DesktopPoint(x: x, y: y)
        }
    }

    private static func spot(of call: DesktopToolCall) -> Spot? {
        switch call.name {
        case "drag":
            if let from = point(call, "from_x", "from_y"), let to = point(call, "to_x", "to_y") { return .drag(from: from, to: to, path: pathPoints(call)) }
            if let from = DesktopToolCall.int(call.args["from_id"]), let to = DesktopToolCall.int(call.args["to_id"]) { return .ids(from: from, to: to) }
            return nil
        case "click_at":
            return point(call, "x", "y").map { .click($0) }
        case "key":
            let list = (call.args["sequence"] as? [Any])?.map { "\($0)".lowercased() } ?? []
            let combo = (call.args["combo"] as? String)?.lowercased()
            // A key pressed again and again is that key: 15 page downs and 20 are the same move that moved nothing. Only the order of
            // different keys makes another move.
            var runs: [String] = []
            for key in list.isEmpty ? [combo ?? ""] : list where runs.last != key { runs.append(key) }
            return .keys(runs.joined(separator: ","))
        case "scroll":
            // The way and the area, not the amount: 20, 12 or 6 lines of a list that does not move are the same miss.
            let area = DesktopToolCall.int(call.args["id"]).map(String.init) ?? "main"
            return .scroll("\((call.args["direction"] as? String)?.lowercased() ?? "") \(area)")
        default:
            return nil
        }
    }

    /// The name of a menu item in an `element` field such as `menuitem "Mark Done"`, or nil for any other element.
    package static func menuItemName(inElement element: String) -> String? {
        let prefix = "menuitem \""
        guard element.hasPrefix(prefix), element.hasSuffix("\"") else { return nil }
        return String(element.dropFirst(prefix.count).dropLast())
    }

    /// The refusal for this call, or nil when it may run. `label` is the name of the element a press targets.
    package func check(_ call: DesktopToolCall, label: String = "") -> String? {
        switch call.name {
        case "press", "click":
            if !label.isEmpty, menuCommands.contains(where: { $0.name == label }) { return Self.menuRefusal }
        case "click_at":
            if let at = Self.point(call, "x", "y"), menuCommands.contains(where: { $0.point.map { Self.close($0, at) } ?? false }) { return Self.menuRefusal }
        default: break
        }
        guard let spot = Self.spot(of: call) else { return nil }
        // A key sequence may be repeated on purpose (a game move), so it is refused only after it changed nothing twice (S579).
        let needed: Int
        if case .keys = spot { needed = Self.keyTries } else { needed = 1 }
        guard failed.filter({ Self.matches($0, spot) }).count >= needed else { return nil }
        switch call.name {
        case "drag": return Self.dragRefusal
        case "key": return Self.keyRefusal
        case "scroll": return Self.scrollRefusal
        default: return Self.clickRefusal
        }
    }

    /// The Helper log line for a refusal.
    package static func logLine(for call: DesktopToolCall) -> String {
        func shown(_ value: Double) -> String { String(Int(value.rounded())) }
        let route: String
        switch spot(of: call) {
        case .drag(let from, let to, _)?: route = "\(shown(from.x)),\(shown(from.y)) to \(shown(to.x)),\(shown(to.y))"
        case .ids(let from, let to)?: route = "element \(from) to element \(to)"
        case .click(let at)?: route = "\(shown(at.x)),\(shown(at.y))"
        case .keys(let keys)?: route = keys.count > 40 ? String(keys.prefix(40)) + "..." : keys
        case .scroll(let scroll)?: route = scroll
        case nil: route = ""
        }
        switch call.name {
        case "drag": return "Refused a repeat of a drag that had no effect (\(route))"
        case "key": return "Refused a repeat of key presses that had no effect (\(route))"
        case "scroll": return "Refused a repeat of a scroll that had no effect (\(route))"
        default: return "Refused a repeat of a click that had no effect (\(route))"
        }
    }

    /// The call ran and did nothing: a drag whose check said so, or a click after which the screen stayed the same.
    package mutating func noteNoEffect(_ call: DesktopToolCall) {
        guard let spot = Self.spot(of: call) else { return }
        if case .keys = spot {
            failed.append(spot)  // counted: the same keys are refused from the second miss on
        } else if !failed.contains(where: { Self.matches($0, spot) }) {
            failed.append(spot)
        }
    }

    /// The call pressed a menu item named `name` (its result said so). Kept until the user speaks.
    package mutating func noteMenuCommand(_ call: DesktopToolCall, name: String) {
        menuCommands.append((name: name, point: call.name == "click_at" ? Self.point(call, "x", "y") : nil))
    }

    /// Another action changed the screen, so a repeat may now do something.
    package mutating func screenChanged() { failed = [] }

    /// A new sentence from the user.
    package mutating func userSpoke() { failed = []; menuCommands = [] }
}
