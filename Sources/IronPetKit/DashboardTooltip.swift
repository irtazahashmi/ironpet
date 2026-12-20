import Foundation

/// The logic behind a dashboard `tooltip`, kept free of SwiftUI so the tests run without a window.
public enum DashboardTooltip {
    /// The node types a tooltip may hold. Everything else, and any nested `tooltip`, is dropped when the Mac decodes the view.
    public static let allowedTypes: Set<String> = ["column", "row", "text", "markdown", "image", "stat", "button", "divider", "spacer"]

    /// The node types that can carry a `tooltip`.
    public static let hostTypes: Set<String> = ["stat", "button", "text", "image", "item"]

    /// Whether the tooltip takes clicks, so the pointer has to be able to move into it: it holds a `button` with an action or a
    /// `markdown` with a link. A tooltip that is only text follows the pointer and never takes it.
    public static func isInteractive(_ node: DashboardNode) -> Bool {
        switch node.type {
        case "button": return node.action != nil
        case "markdown": return hasLink(node.text ?? "")
        default: return (node.children ?? []).contains(where: isInteractive)
        }
    }

    /// True for `[title](address)` and for a bare http or https address.
    static func hasLink(_ markdown: String) -> Bool {
        markdown.range(of: #"\[[^\]]*\]\([^)\s]+\)|https?://\S"#, options: .regularExpression) != nil
    }

    /// The words of a tooltip, for the VoiceOver hint of the element it belongs to.
    public static func plainText(_ node: DashboardNode) -> String {
        var parts: [String] = []
        switch node.type {
        case "text", "markdown": parts.append(node.text ?? "")
        case "stat": parts.append([node.label, node.value, node.caption].compactMap { $0 }.joined(separator: " "))
        case "button": parts.append(node.label ?? "")
        case "image": parts.append(node.text ?? "")
        default: break
        }
        parts += (node.children ?? []).map(plainText)
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The point of a chart under the pointer, for a plot `width` points wide and `count` points. `x` is measured from the plot's
    /// left edge. Nil outside the plot and for an empty chart. A bar owns its whole slot. A line owns the span around each of its
    /// points, so the nearest point wins.
    public static func index(atX x: Double, width: Double, count: Int, bars: Bool) -> Int? {
        guard count > 0, width > 0, x.isFinite, x >= 0, x <= width else { return nil }
        if bars {
            return min(count - 1, Int(x / (width / Double(count))))
        }
        guard count > 1 else { return 0 }
        let step = width / Double(count - 1)
        return min(count - 1, Int((x / step).rounded()))
    }

    /// The area of point `index` in a plot of `width` by `height`, which a popover points at: a bar's slot, or a strip around a line point.
    public static func anchorRect(index: Int, count: Int, width: Double, height: Double, bars: Bool) -> CGRect {
        guard count > 0, index >= 0, index < count else { return CGRect(x: 0, y: 0, width: width, height: height) }
        if bars {
            let slot = width / Double(count)
            return CGRect(x: slot * Double(index), y: 0, width: slot, height: height)
        }
        let x = count > 1 ? width / Double(count - 1) * Double(index) : width / 2
        return CGRect(x: x - 4, y: 0, width: 8, height: height)
    }

    /// Where a tooltip of `size` goes for a pointer at `pointer`, with `bounds` the space it may use (all in one coordinate space,
    /// origin top left). It sits right of and below the pointer, flips to the left or above where it would leave `bounds`, and
    /// is pushed back inside when neither side fits.
    public static func place(pointer: CGPoint, size: CGSize, bounds: CGRect, gap: Double = 14) -> CGPoint {
        var x = pointer.x + gap
        if x + size.width > bounds.maxX { x = pointer.x - gap - size.width }
        var y = pointer.y + gap
        if y + size.height > bounds.maxY { y = pointer.y - gap - size.height }
        x = max(bounds.minX, min(x, bounds.maxX - size.width))
        y = max(bounds.minY, min(y, bounds.maxY - size.height))
        return CGPoint(x: x, y: y)
    }

    /// The tooltip of entry `index` in a `tooltips` array. Nil when the array is short or the entry is empty.
    public static func entry(_ tooltips: [DashboardNode?]?, _ index: Int) -> DashboardNode? {
        guard let tooltips, tooltips.indices.contains(index) else { return nil }
        return tooltips[index]
    }
}

/// Whether one tooltip is open, as the pointer moves between its source and the tooltip. The caller passes the clock in, so a test
/// needs no sleep. After an event, `deadline` says when to call `tick(now:)`, and a view schedules one timer for it.
public struct DashboardTooltipHover: Equatable, Sendable {
    /// The tooltip takes clicks. A text-only one never takes the pointer, so leaving its source closes it at once.
    public let interactive: Bool
    /// How long the pointer may be between the source and an interactive tooltip, in seconds.
    public let grace: TimeInterval
    public private(set) var isOpen = false
    /// When an open tooltip closes unless the pointer comes back. Nil when none is due.
    public private(set) var deadline: TimeInterval?
    private var overSource = false
    private var overTip = false

    public init(interactive: Bool, grace: TimeInterval = 0.3) {
        self.interactive = interactive
        self.grace = grace
    }

    public mutating func sourceEntered(now: TimeInterval) {
        overSource = true
        isOpen = true
        deadline = nil
    }

    public mutating func sourceLeft(now: TimeInterval) {
        overSource = false
        settle(now: now)
    }

    public mutating func tipEntered(now: TimeInterval) {
        guard interactive, isOpen else { return }
        overTip = true
        deadline = nil
    }

    public mutating func tipLeft(now: TimeInterval) {
        overTip = false
        settle(now: now)
    }

    /// A click inside the tooltip ran a handler or opened a link. The tooltip closes at once.
    public mutating func actionRan() {
        isOpen = false
        overSource = false
        overTip = false
        deadline = nil
    }

    /// Closes the tooltip when its grace delay has passed.
    public mutating func tick(now: TimeInterval) {
        guard let deadline, now >= deadline else { return }
        isOpen = false
        overTip = false
        self.deadline = nil
    }

    private mutating func settle(now: TimeInterval) {
        guard isOpen, !overSource, !overTip else { return }
        if interactive {
            deadline = now + grace
        } else {
            isOpen = false
            deadline = nil
        }
    }
}
