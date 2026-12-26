import Foundation

// The four general components a client draws without asking the host: `tabs`, `more`, `range` and a scrolling `row`. The choices
// they make (which tab shows, which children show, how full the bar is) are pure functions here, so a unit test covers them.

/// The selection of a `tabs` node. The pick is local state of the view: no handler runs and nothing goes to the host.
public enum DashboardTabs {
    /// The index of the option that shows. A pick inside the options wins, else the option equal to `value`, else the first. Nil when there are no options.
    public static func selectedIndex(options: [String], value: String?, picked: Int?) -> Int? {
        guard !options.isEmpty else { return nil }
        if let picked, options.indices.contains(picked) { return picked }
        if let value, let index = options.firstIndex(of: value) { return index }
        return 0
    }

    /// The child under the selected option. Nil when the node has no such child.
    public static func selectedChild(_ node: DashboardNode, picked: Int?) -> DashboardNode? {
        guard let index = selectedIndex(options: node.options ?? [], value: node.value, picked: picked) else { return nil }
        let kids = node.children ?? []
        return kids.indices.contains(index) ? kids[index] : nil
    }
}

/// The children a `more` node shows. `lines` holds the count of children shown before the button, 5 when it is missing.
public enum DashboardMore {
    public static let defaultCount = 5

    public static func count(_ node: DashboardNode) -> Int {
        guard let lines = node.lines, lines >= 0 else { return defaultCount }
        return lines
    }

    /// True when there are more children than the count, so the button shows.
    public static func hasButton(_ node: DashboardNode) -> Bool { (node.children ?? []).count > count(node) }

    /// The children that show: the first `count` while collapsed, all of them once expanded.
    public static func visible(_ node: DashboardNode, expanded: Bool) -> [DashboardNode] {
        let kids = node.children ?? []
        return expanded || !hasButton(node) ? kids : Array(kids.prefix(count(node)))
    }

    /// The button's title. `label` replaces "Show more" and "Show less" is fixed.
    public static func buttonTitle(_ node: DashboardNode, expanded: Bool) -> String {
        expanded ? "Show less" : (node.label.flatMap { $0.isEmpty ? nil : $0 } ?? "Show more")
    }
}

/// The geometry and the spoken value of a `range` node.
public enum DashboardRange {
    /// The limits and the two ends, clamped to the limits and put in order. A missing or non-finite value falls back to 0, 1 and the limits.
    public static func bounds(_ node: DashboardNode) -> (min: Double, max: Double, low: Double, high: Double) {
        func finite(_ v: Double?) -> Double? { v.flatMap { $0.isFinite ? $0 : nil } }
        var lo = finite(node.min) ?? 0
        var hi = finite(node.max) ?? 1
        if lo > hi { swap(&lo, &hi) }
        let points = node.points ?? []
        let a = Swift.min(hi, Swift.max(lo, finite(points.first) ?? lo))
        let b = Swift.min(hi, Swift.max(lo, finite(points.dropFirst().first) ?? hi))
        return (lo, hi, Swift.min(a, b), Swift.max(a, b))
    }

    /// Where the filled part starts and ends along the track, each from 0 to 1. A zero-width range fills nothing.
    public static func fractions(_ node: DashboardNode) -> (start: Double, end: Double) {
        let b = bounds(node)
        let span = b.max - b.min
        guard span > 0 else { return (0, 0) }
        return ((b.low - b.min) / span, (b.high - b.min) / span)
    }

    /// "8 to 21". A whole number has no decimals, anything else at most two.
    public static func valueText(_ node: DashboardNode) -> String {
        let b = bounds(node)
        return "\(number(b.low)) to \(number(b.high))"
    }

    /// What VoiceOver reads: the label, then the span.
    public static func accessibilityText(_ node: DashboardNode) -> String {
        [node.text, valueText(node)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    static func number(_ v: Double) -> String {
        v == v.rounded() && abs(v) < 1e15 ? String(Int(v)) : String(format: "%g", (v * 100).rounded() / 100)
    }
}

#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

/// A `tabs` node: a segmented picker with the title before it and the child of the picked option below. The pick lives here.
public struct DashboardTabsView: View {
    let node: DashboardNode
    let scale: CGFloat
    let onAction: (String) -> Void
    @State private var picked: Int?

    /// `pick` and `expanded` start the local state. A preview uses them to draw the second tab and the expanded list.
    public init(node: DashboardNode, scale: CGFloat, pick: Int? = nil, onAction: @escaping (String) -> Void) {
        self.node = node; self.scale = scale; self.onAction = onAction
        _picked = State(initialValue: pick)
    }

    public var body: some View {
        let options = node.options ?? []
        let selected = DashboardTabs.selectedIndex(options: options, value: node.value, picked: picked)
        VStack(alignment: .leading, spacing: 10) {
            if !options.isEmpty {
                HStack(spacing: 10) {
                    if let title = node.text, !title.isEmpty {
                        Text(title).font(.system(size: 13 * scale, weight: .medium)).foregroundStyle(.secondary).fixedSize()
                    }
                    Picker(node.text ?? "", selection: Binding(get: { selected ?? 0 }, set: { picked = $0 })) {
                        ForEach(Array(options.enumerated()), id: \.offset) { index, option in Text(option).tag(index) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            if let child = DashboardTabs.selectedChild(node, picked: picked) {
                DashboardNodeView(node: child, scale: scale, onAction: onAction).equatable()
                    .id(selected)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A `more` node: the first children and a button that shows the rest. The toggle lives here.
public struct DashboardMoreView: View {
    let node: DashboardNode
    let scale: CGFloat
    let onAction: (String) -> Void
    @State private var expanded: Bool

    public init(node: DashboardNode, scale: CGFloat, expanded: Bool = false, onAction: @escaping (String) -> Void) {
        self.node = node; self.scale = scale; self.onAction = onAction
        _expanded = State(initialValue: expanded)
    }

    public var body: some View {
        let shown = DashboardNodeIDs.identified(DashboardMore.visible(node, expanded: expanded))
        VStack(alignment: .leading, spacing: 12) {
            ForEach(shown) { entry in
                DashboardNodeView(node: entry.node, scale: scale, onAction: onAction).equatable()
            }
            if DashboardMore.hasButton(node) {
                Button(DashboardMore.buttonTitle(node, expanded: expanded)) { expanded.toggle() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12 * scale, weight: .medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A `range` node: a track with the part from low to high filled in the tone's colour.
public struct DashboardRangeView: View {
    let node: DashboardNode
    let scale: CGFloat

    public init(node: DashboardNode, scale: CGFloat) { self.node = node; self.scale = scale }

    public var body: some View {
        let f = DashboardRange.fractions(node)
        let fill = node.tone == nil ? Color.accentColor : DashboardColors.tone(node.tone)
        VStack(alignment: .leading, spacing: 4) {
            if let label = node.text {
                HStack {
                    Text(label).font(.system(size: 11 * scale)).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(DashboardRange.valueText(node)).font(.system(size: 11 * scale).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(fill)
                        .frame(width: max(geo.size.width * (f.end - f.start), 0))
                        .offset(x: geo.size.width * f.start)
                }
            }
            .frame(height: 6 * scale)
            if let caption = node.caption { Text(caption).font(.system(size: 11 * scale)).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.text ?? "")
        .accessibilityValue(DashboardRange.valueText(node))
    }
}
#endif
