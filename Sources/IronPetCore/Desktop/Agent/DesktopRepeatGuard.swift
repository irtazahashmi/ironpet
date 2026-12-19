import Foundation

/// Refuses a drag, or a click at a point, that the task already made once with no effect. A model that sees "no effect" and tries the same
/// drag again gets the same nothing, so the repeat is refused as a tool error that names the other ways.
///
/// The guard lifts when the screen changed since (another action moved something) or when the user spoke: he may have fixed the cause.
package struct DesktopRepeatGuard {
    /// Two points are the same place within this many pixels of the screen picture.
    package static let slack = 8.0
    package static let dragRefusal = "The same drag already had no effect. Do not repeat it: try another way, such as opening the item and changing it in its editor, an element action or a menu, or tell the user you could not."
    package static let clickRefusal = "The same click already had no effect. Do not repeat it: try another way, such as opening the item and changing it in its editor, an element action or a menu, or tell the user you could not."

    private enum Spot: Equatable {
        case drag(from: DesktopPoint, to: DesktopPoint, path: [DesktopPoint])
        case ids(from: Int, to: Int)
        case click(DesktopPoint)
    }

    private var failed: [Spot] = []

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
        default:
            return nil
        }
    }

    /// The refusal for this call, or nil when it may run.
    package func check(_ call: DesktopToolCall) -> String? {
        guard let spot = Self.spot(of: call), failed.contains(where: { Self.matches($0, spot) }) else { return nil }
        return call.name == "drag" ? Self.dragRefusal : Self.clickRefusal
    }

    /// The Helper log line for a refusal.
    package static func logLine(for call: DesktopToolCall) -> String {
        func shown(_ value: Double) -> String { String(Int(value.rounded())) }
        let route: String
        switch spot(of: call) {
        case .drag(let from, let to, _)?: route = "\(shown(from.x)),\(shown(from.y)) to \(shown(to.x)),\(shown(to.y))"
        case .ids(let from, let to)?: route = "element \(from) to element \(to)"
        case .click(let at)?: route = "\(shown(at.x)),\(shown(at.y))"
        case nil: route = ""
        }
        return call.name == "drag" ? "Refused a repeat of a drag that had no effect (\(route))" : "Refused a repeat of a click that had no effect (\(route))"
    }

    /// The call ran and did nothing: a drag whose check said so, or a click after which the screen stayed the same.
    package mutating func noteNoEffect(_ call: DesktopToolCall) {
        guard let spot = Self.spot(of: call), !failed.contains(where: { Self.matches($0, spot) }) else { return }
        failed.append(spot)
    }

    /// Another action changed the screen, so a repeat may now do something.
    package mutating func screenChanged() { failed = [] }

    /// A new sentence from the user.
    package mutating func userSpoke() { failed = [] }
}
