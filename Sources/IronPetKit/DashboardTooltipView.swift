#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

private struct DashboardInTooltipKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DashboardTooltipOpenKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Opens the tooltip of the element around a node, for a `Button` that holds the touch itself.
    var dashboardTooltipOpen: (() -> Void)? {
        get { self[DashboardTooltipOpenKey.self] }
        set { self[DashboardTooltipOpenKey.self] = newValue }
    }

    /// True inside a tooltip, where a node's own `tooltip` is ignored.
    var dashboardInTooltip: Bool {
        get { self[DashboardInTooltipKey.self] }
        set { self[DashboardInTooltipKey.self] = newValue }
    }
}

/// What a tooltip shows: the allowed node types, drawn with the same code as the dashboard at a compact size, on the window colour.
public struct DashboardTooltipContent: View {
    public let node: DashboardNode
    public let scale: CGFloat
    public let onAction: (String) -> Void

    public init(node: DashboardNode, scale: CGFloat = 1, onAction: @escaping (String) -> Void) {
        self.node = node
        self.scale = scale
        self.onAction = onAction
    }

    public var body: some View {
        DashboardNodeView(node: node, scale: scale * 0.92, onAction: onAction)
            .environment(\.dashboardInTooltip, true)
            .environment(\.dashboardTooltipOpen, nil)
            .frame(maxWidth: 280, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .background(SharedTheme.window)
    }
}

/// The part of an element a tooltip belongs to. `key` tells two parts of one element apart, such as two bars. `anchor` is the area a
/// popover points at, in the element's own coordinates. Nil means the whole element.
struct DashboardTooltipTarget: Equatable {
    var key: Int
    var node: DashboardNode
    var anchor: CGRect?
}

/// The open or closed state of one element's tooltip.
@MainActor
final class DashboardTooltipModel: ObservableObject {
    @Published private(set) var hover = DashboardTooltipHover(interactive: false)
    @Published private(set) var target: DashboardTooltipTarget?
    @Published private(set) var pointer: CGPoint = .zero
    private var timer: Task<Void, Never>?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var isOpen: Bool { hover.isOpen && target != nil }
    /// The part the open tooltip belongs to, for the highlight of a chart.
    var activeKey: Int? { isOpen ? target?.key : nil }

    func pointerMoved(_ point: CGPoint, target new: DashboardTooltipTarget?) {
        guard let new else { pointerLeft(); return }
        var next = hover
        let interactive = DashboardTooltip.isInteractive(new.node)
        if next.interactive != interactive { next = DashboardTooltipHover(interactive: interactive) }
        next.sourceEntered(now: now)
        if next != hover { hover = next }
        if target != new { target = new }
        if !interactive, pointer != point { pointer = point }
        schedule()
    }

    func pointerLeft() {
        var next = hover
        next.sourceLeft(now: now)
        if next != hover { hover = next }
        schedule()
    }

    func tipEntered() { update { $0.tipEntered(now: now) } }
    func tipLeft() { update { $0.tipLeft(now: now) } }

    /// A click in the tooltip ran a handler or opened a link, or the system dismissed the popover.
    func dismiss() { update { $0.actionRan() } }

    /// A long press on the iPhone opens the tooltip for the part under the finger.
    func present(_ new: DashboardTooltipTarget) {
        var next = DashboardTooltipHover(interactive: DashboardTooltip.isInteractive(new.node))
        next.sourceEntered(now: now)
        hover = next
        target = new
    }

    private func update(_ change: (inout DashboardTooltipHover) -> Void) {
        var next = hover
        change(&next)
        if next != hover { hover = next }
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard let deadline = hover.deadline else { return }
        let wait = max(0, deadline - now)
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.update { $0.tick(now: self.now) }
        }
    }
}

private struct DashboardFramePreference: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

private struct DashboardTipSizePreference: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

/// The last place a finger touched, kept outside view state so a scroll does not redraw the element.
private final class DashboardTouchBox {
    var location: CGPoint?
    var presented = false
}

/// A long press that opens a tooltip, with the place of the finger when it is known. The row's tap does not run on release, because a
/// tap gesture ends when the finger stays down for the press.
///
/// From iOS 18 it is a UIKit recogniser that fails when the finger moves more than 10 points before 0.4 s, so a touch that scrolls
/// is never a long press. Before iOS 18 it is a SwiftUI long press followed by a drag that reads the place. A drag that starts on
/// touch-down is no option on either, because it keeps the scroll view from taking a vertical drag.
private struct DashboardLongPress: ViewModifier {
    let touch: DashboardTouchBox
    let onPress: (CGPoint?) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18, *) {
            content.gesture(DashboardLongPressRecognizer(onPress: onPress))
        } else {
            legacy(content)
        }
        #else
        legacy(content)
        #endif
    }

    private func legacy(_ content: Content) -> some View {
        content.simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4, maximumDistance: 10)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                .onChanged { value in
                    // A press that is still running or was cancelled by a scroll never reaches `onEnded`, so reset here.
                    guard case .second(true, let drag) = value else { touch.presented = false; return }
                    if let drag { touch.location = drag.location }
                    guard !touch.presented else { return }
                    touch.presented = true
                    onPress(touch.location)
                }
                .onEnded { _ in touch.presented = false; touch.location = nil }
        )
    }
}

#if os(iOS)
@available(iOS 18, *)
private struct DashboardLongPressRecognizer: UIGestureRecognizerRepresentable {
    let onPress: (CGPoint?) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.4
        recognizer.allowableMovement = 10
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        if recognizer.state == .began { onPress(context.converter.localLocation) }
    }
}
#endif

/// Shows the tooltip a `resolve` call finds under the pointer. On the Mac a text-only tooltip follows the pointer and an
/// interactive one is a popover that the pointer may enter. On the iPhone a long press opens a popover.
struct DashboardTooltipModifier: ViewModifier {
    @ObservedObject var model: DashboardTooltipModel
    let resolve: (CGPoint, CGSize) -> DashboardTooltipTarget?
    let scale: CGFloat
    let onAction: (String) -> Void

    @State private var frame: CGRect = .zero
    @State private var tipSize: CGSize = .zero
    @State private var touch = DashboardTouchBox()
    @Environment(\.dashboardMarkdown) private var markdown
    @Environment(\.dashboardLocalImage) private var localImage

    func body(content: Content) -> some View {
        let tracked = content
            .background(GeometryReader { proxy in Color.clear.preference(key: DashboardFramePreference.self, value: proxy.frame(in: .global)) })
            .onPreferenceChange(DashboardFramePreference.self) { frame = $0 }
            .zIndex(model.isOpen ? 1 : 0)
        #if os(macOS)
        tracked
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): model.pointerMoved(point, target: resolve(point, frame.size))
                case .ended: model.pointerLeft()
                }
            }
            .overlay(alignment: .topLeading) { followingTip }
            .popover(isPresented: popoverOpen, attachmentAnchor: attachment, arrowEdge: .bottom) {
                tip.onHover { inside in if inside { model.tipEntered() } else { model.tipLeft() } }
            }
        #else
        tracked
            .modifier(DashboardLongPress(touch: touch) { point in
                if let target = resolve(point ?? CGPoint(x: frame.width / 2, y: frame.height / 2), frame.size) { model.present(target) }
            })
            .popover(isPresented: popoverOpen, attachmentAnchor: attachment, arrowEdge: .top) {
                tip.presentationCompactAdaptation(.popover)
            }
        #endif
    }

    private var popoverOpen: Binding<Bool> {
        Binding(
            get: {
                #if os(macOS)
                model.isOpen && model.hover.interactive
                #else
                model.isOpen
                #endif
            },
            set: { open in if !open { model.dismiss() } }
        )
    }

    private var attachment: PopoverAttachmentAnchor {
        let rect = model.target?.anchor ?? CGRect(origin: .zero, size: frame.size)
        return .rect(.rect(rect))
    }

    /// The tooltip with its handlers wrapped, so a click also closes it, and the environment a popover would otherwise drop.
    @ViewBuilder private var tip: some View {
        if let target = model.target {
            DashboardTooltipContent(node: target.node, scale: scale) { id in
                model.dismiss()
                onAction(id)
            }
            .environment(\.dashboardMarkdown, markdown)
            .environment(\.dashboardLocalImage, localImage)
            .environment(\.openURL, OpenURLAction { _ in
                model.dismiss()
                return .systemAction
            })
        }
    }

    #if os(macOS)
    @ViewBuilder private var followingTip: some View {
        if model.isOpen, !model.hover.interactive, let target = model.target {
            DashboardTooltipContent(node: target.node, scale: scale) { _ in }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .background(GeometryReader { proxy in Color.clear.preference(key: DashboardTipSizePreference.self, value: proxy.size) })
                .onPreferenceChange(DashboardTipSizePreference.self) { tipSize = $0 }
                .fixedSize()
                .offset(x: placement.x, y: placement.y)
                .allowsHitTesting(false)
        }
    }

    /// Where the following tip goes, in the element's coordinates. The window's content area limits it, so the scroll view's edge does not clip it.
    private var placement: CGPoint {
        let window = NSApp?.keyWindow?.contentView?.bounds.size ?? CGSize(width: 10_000, height: 10_000)
        let bounds = CGRect(x: -frame.minX, y: -frame.minY, width: window.width, height: window.height)
        return DashboardTooltip.place(pointer: model.pointer, size: tipSize, bounds: bounds)
    }
    #endif
}

/// A tooltip on a whole element: a `stat`, `button`, `text`, `image` or list item. Nil leaves the element as it is.
struct DashboardTooltipped: ViewModifier {
    let tip: DashboardNode?
    let scale: CGFloat
    let onAction: (String) -> Void
    @StateObject private var model = DashboardTooltipModel()
    @Environment(\.dashboardInTooltip) private var inTooltip

    @ViewBuilder func body(content: Content) -> some View {
        if let tip, !inTooltip {
            content
                .environment(\.dashboardTooltipOpen, { model.present(DashboardTooltipTarget(key: 0, node: tip, anchor: nil)) })
                .modifier(DashboardTooltipModifier(model: model, resolve: { _, _ in DashboardTooltipTarget(key: 0, node: tip, anchor: nil) }, scale: scale, onAction: onAction))
                .accessibilityHint(Text(DashboardTooltip.plainText(tip)))
        } else {
            content
        }
    }
}

/// The values of a chart with the hovered one picked out: a bar at full tone while the others dim, or a dot on the line.
public struct DashboardChartPlot: View {
    let points: [Double]
    let bars: Bool
    var highlight: Int?

    public init(points: [Double], bars: Bool, highlight: Int? = nil) {
        self.points = points
        self.bars = bars
        self.highlight = highlight
    }

    private var active: Int? { highlight.flatMap { points.indices.contains($0) ? $0 : nil } }

    public var body: some View {
        ZStack {
            DashboardChartShape(points: points, bars: bars).opacity(active != nil && bars ? 0.35 : 1)
            if let active { DashboardChartShape(points: points, bars: bars, only: active) }
        }
    }
}

/// A `chart` node. A point with a tooltip shows it under the pointer or the finger, and the point stands out while it does.
struct DashboardChartNode: View {
    let node: DashboardNode
    let scale: CGFloat
    let onAction: (String) -> Void
    @StateObject private var model = DashboardTooltipModel()
    @Environment(\.dashboardInTooltip) private var inTooltip

    private var points: [Double] { node.points ?? [] }
    private var bars: Bool { node.chart == "bar" }
    private var hasTooltips: Bool { !inTooltip && (node.tooltips ?? []).contains { $0 != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = node.text { Text(title).font(.system(size: 12 * scale, weight: .semibold)) }
            plot
                .frame(height: 90)
                .foregroundStyle(DashboardColors.tone(node.tone ?? "info"))
            if let labels = node.labels, !labels.isEmpty {
                HStack { ForEach(Array(labels.enumerated()), id: \.offset) { _, label in Text(label).font(.system(size: 10 * scale)).foregroundStyle(.secondary).frame(maxWidth: .infinity) } }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
    }

    @ViewBuilder private var plot: some View {
        if hasTooltips {
            DashboardChartPlot(points: points, bars: bars, highlight: model.activeKey)
                .contentShape(Rectangle())
                .modifier(DashboardTooltipModifier(model: model, resolve: target(at:in:), scale: scale, onAction: onAction))
                .accessibilityHint(Text(hint))
        } else {
            DashboardChartPlot(points: points, bars: bars)
        }
    }

    private func target(at point: CGPoint, in size: CGSize) -> DashboardTooltipTarget? {
        guard let index = DashboardTooltip.index(atX: point.x, width: size.width, count: points.count, bars: bars),
              let tip = DashboardTooltip.entry(node.tooltips, index) else { return nil }
        let anchor = DashboardTooltip.anchorRect(index: index, count: points.count, width: size.width, height: size.height, bars: bars)
        return DashboardTooltipTarget(key: index, node: tip, anchor: anchor)
    }

    /// Every point's tooltip as one hint, because a chart has no VoiceOver element per bar.
    private var hint: String {
        let labels = node.labels ?? []
        return (node.tooltips ?? []).enumerated().compactMap { index, tip in
            guard let tip else { return nil }
            let text = DashboardTooltip.plainText(tip)
            return labels.indices.contains(index) && !labels[index].isEmpty ? "\(labels[index]): \(text)" : text
        }.joined(separator: ". ")
    }
}

private struct DashboardRowFramesPreference: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// The rows of a `table` node. A row with a tooltip shows it while the pointer is anywhere on the row.
struct DashboardTableNode: View {
    let node: DashboardNode
    let scale: CGFloat
    let onAction: (String) -> Void
    @StateObject private var model = DashboardTooltipModel()
    @State private var rowFrames: [Int: CGRect] = [:]
    @Environment(\.dashboardInTooltip) private var inTooltip

    private var hasTooltips: Bool { !inTooltip && (node.tooltips ?? []).contains { $0 != nil } }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            grid.padding(10)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
    }

    @ViewBuilder private var grid: some View {
        let columns = node.columns ?? []
        let rows = node.rows ?? []
        let plain = Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            if !columns.isEmpty {
                GridRow { ForEach(Array(columns.enumerated()), id: \.offset) { _, name in Text(name).font(.system(size: 11 * scale, weight: .semibold)).foregroundStyle(.secondary) } }
                Divider()
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                        Text(cell).font(.system(size: 12 * scale))
                            .background(rowMarker(index: index, first: column == 0))
                    }
                }
            }
        }
        if hasTooltips {
            plain
                .coordinateSpace(name: "dashboardTable")
                .onPreferenceChange(DashboardRowFramesPreference.self) { rowFrames = $0 }
                .modifier(DashboardTooltipModifier(model: model, resolve: target(at:in:), scale: scale, onAction: onAction))
                .accessibilityHint(Text((node.tooltips ?? []).enumerated().compactMap { index, tip in
                    tip.map { "Row \(index + 1): \(DashboardTooltip.plainText($0))" }
                }.joined(separator: ". ")))
        } else {
            plain
        }
    }

    /// Reports the height and position of a row through its first cell.
    @ViewBuilder private func rowMarker(index: Int, first: Bool) -> some View {
        if first, hasTooltips, DashboardTooltip.entry(node.tooltips, index) != nil {
            GeometryReader { proxy in
                Color.clear.preference(key: DashboardRowFramesPreference.self, value: [index: proxy.frame(in: .named("dashboardTable"))])
            }
        }
    }

    private func target(at point: CGPoint, in size: CGSize) -> DashboardTooltipTarget? {
        // The gap between two rows belongs to the row above it.
        for (index, frame) in rowFrames.sorted(by: { $0.key < $1.key }) where point.y >= frame.minY - 3 && point.y <= frame.maxY + 3 {
            guard let tip = DashboardTooltip.entry(node.tooltips, index) else { return nil }
            return DashboardTooltipTarget(key: index, node: tip, anchor: CGRect(x: 0, y: frame.minY, width: size.width, height: frame.height))
        }
        return nil
    }
}

extension View {
    /// Adds a tooltip when `tip` is set.
    func dashboardTooltip(_ tip: DashboardNode?, scale: CGFloat, onAction: @escaping (String) -> Void) -> some View {
        modifier(DashboardTooltipped(tip: tip, scale: scale, onAction: onAction))
    }
}
#endif
