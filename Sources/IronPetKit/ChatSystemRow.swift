#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Sizes shared by the quiet one-line rows in a transcript: "Ran 2 commands" and "Automation: Task review".
public enum ChatSystemRowMetrics {
    /// Both rows start where an assistant reply's text starts (24 pt pet face and an 8 pt gap).
    public static let leading: CGFloat = 32
    public static let iconColumn: CGFloat = 14
    public static let spacing: CGFloat = 6
    public static let verticalPadding: CGFloat = 4
    public static let fontSize: CGFloat = 11.5
    public static let chevronSize: CGFloat = 9
}

/// One quiet line in the transcript: an icon in a fixed column, a label, then a chevron that turns when the row is open.
/// The tool-step row and the notice row both draw through this, so they share the leading edge, the icon column, the
/// baseline, the height and the chevron position. `detail` shows under the line while `expanded` is set.
public struct ChatSystemRow<Icon: View, Detail: View>: View {
    let expanded: Bool
    /// False for a row with nothing to open: the chevron is hidden and a tap does nothing.
    let canExpand: Bool
    let scale: CGFloat
    let identifier: String
    let label: Text
    let icon: Icon
    let toggle: () -> Void
    let detail: Detail
    @State private var hovering = false

    public init(expanded: Bool, canExpand: Bool = true, scale: CGFloat = 1, identifier: String = "", label: Text,
                toggle: @escaping () -> Void, @ViewBuilder icon: () -> Icon, @ViewBuilder detail: () -> Detail) {
        self.expanded = expanded
        self.canExpand = canExpand
        self.scale = scale
        self.identifier = identifier
        self.label = label
        self.toggle = toggle
        self.icon = icon()
        self.detail = detail()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { if canExpand { toggle() } }) {
                HStack(spacing: ChatSystemRowMetrics.spacing) {
                    icon.frame(width: ChatSystemRowMetrics.iconColumn * scale)
                    label.lineLimit(1).truncationMode(.tail)
                    if canExpand {
                        Image(systemName: SharedSymbols.chevron)
                            .font(.system(size: ChatSystemRowMetrics.chevronSize * scale, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .opacity(hovering || expanded ? 1 : 0.6)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: ChatSystemRowMetrics.fontSize * scale))
                .foregroundStyle(hovering && canExpand ? .primary : .secondary)
                .padding(.vertical, ChatSystemRowMetrics.verticalPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { inside in
                hovering = inside
                #if canImport(AppKit)
                if canExpand { if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
                #endif
            }
            .accessibilityIdentifier(identifier)
            if expanded { detail }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, ChatSystemRowMetrics.leading)
    }
}

/// The status mark of one tool step: a spinner while it runs, then a green check or a red cross.
public struct ChatStepIcon: View {
    let ok: Bool?

    public init(_ ok: Bool?) { self.ok = ok }

    public var body: some View {
        switch ok {
        case nil: ChatStepSpinner().frame(width: 12, height: 12)
        case true?: Image(systemName: SharedSymbols.done).foregroundStyle(.green)
        case false?: Image(systemName: SharedSymbols.removeAttachment).foregroundStyle(.red)
        }
    }
}

/// A small rotating arc for a running step. An indeterminate `ProgressView` starts a threaded AppKit animation that parks a
/// global dispatch worker for as long as it is on screen, so a transcript with many running steps used up the shared pool.
/// On the Mac the arc turns in Core Animation: a per-frame `TimelineView` re-ran layout of the whole transcript on every
/// tick, so a long chat kept the main thread busy, and typing lagged, for as long as a step ran.
public struct ChatStepSpinner: View {
    let size: CGFloat

    public init(size: CGFloat = 10) { self.size = size }

    public var body: some View {
        #if canImport(AppKit)
        ArcSpinner().frame(width: size, height: size)
        #else
        TimelineView(.animation) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            Circle()
                .trim(from: 0, to: 0.7)
                .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(turn * 360))
        }
        .frame(width: size, height: size)
        #endif
    }
}

#if canImport(AppKit)
/// The Mac spinner: a stroked arc in a shape layer, turned by a repeating Core Animation rotation.
public struct ArcSpinner: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> ArcView { ArcView() }
    public func updateNSView(_ view: ArcView, context: Context) {}

    public final class ArcView: NSView {
        public static let cycle: CFTimeInterval = 0.9
        public static let reducedMotionCycle: CFTimeInterval = 1.8
        public static let animationKey = "spin"
        static let lineWidth: CGFloat = 1.5

        private let arc = CAShapeLayer()
        private var occlusionObserver: NSObjectProtocol?
        /// Tests set this to exercise the Reduce Motion path.
        public var reduceMotionOverride: Bool?

        override public init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            arc.fillColor = nil
            arc.lineWidth = Self.lineWidth
            arc.lineCap = .round
            arc.strokeEnd = 0.7
            arc.strokeColor = NSColor.secondaryLabelColor.cgColor
            layer?.addSublayer(arc)
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit { if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) } }

        var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

        /// One full turn, clockwise on screen. The view is not flipped, so clockwise is a negative angle.
        public static func animation(reduceMotion: Bool) -> CABasicAnimation {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = reduceMotion ? reducedMotionCycle : cycle
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            return spin
        }

        /// Replaces any old rotation, so a re-hosted view never runs two at once.
        func installAnimation() {
            arc.removeAnimation(forKey: Self.animationKey)
            arc.add(Self.animation(reduceMotion: reduceMotion), forKey: Self.animationKey)
        }

        override public func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            guard let window else { arc.removeAnimation(forKey: Self.animationKey); return }
            installAnimation()
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                // Safe: the observer was registered with queue: .main, so this closure already runs on the main thread.
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.occlusionState.contains(.visible) else { return }
                    self.installAnimation()
                }
            }
        }

        override public func layout() {
            super.layout()
            // The layer turns around its position, so it fills the view and the circle is drawn inside it.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arc.bounds = bounds
            arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
            let inset = Self.lineWidth / 2
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            CATransaction.commit()
        }

        override public func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                arc.strokeColor = NSColor.secondaryLabelColor.cgColor
            }
        }

        public var spinAnimation: CAAnimation? { arc.animation(forKey: Self.animationKey) }
    }
}
#endif

/// The mark on the folded tool line: a spinner while a step runs, an orange warning when one failed, a check otherwise.
public struct ChatToolRunIcon: View {
    let state: ChatToolSteps.State

    public init(_ state: ChatToolSteps.State) { self.state = state }

    public var body: some View {
        switch state {
        case .running: ChatStepIcon(nil)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .done: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        }
    }
}

/// The card under an open row: the steps of a tool run, one per line with a hairline between them.
public struct ChatStepList<Row: View>: View {
    let count: Int
    let row: (Int) -> Row

    public init(count: Int, @ViewBuilder row: @escaping (Int) -> Row) {
        self.count = count
        self.row = row
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                if index > 0 { Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1) }
                row(index)
            }
        }
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.top, 2)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

private struct ToolStepTruncationKey: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?
    init(_ id: String?) { self.id = id }
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

/// One row inside `ChatStepList`: a single tail-truncated line when collapsed, and full wrapped selectable text when expanded.
/// Short rows that fit on one line stay plain and non-interactive, matching how they drew before.
public struct ChatToolStepRow: View {
    let ok: Bool?
    let preview: Text
    let full: Text
    let hasNewlines: Bool
    let ranOn: String?
    let ranOnIdentifier: String?
    let scale: CGFloat
    let forceExpanded: Bool
    let stepIdentifier: String?
    @State private var expanded: Bool
    @State private var isTruncated = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if canImport(AppKit)
    @State private var cursorPushed = false
    #endif

    public init(ok: Bool?, preview: Text, full: Text, hasNewlines: Bool, ranOn: String? = nil,
                ranOnIdentifier: String? = nil, scale: CGFloat = 1, forceExpanded: Bool = false,
                initialExpanded: Bool = false, stepIdentifier: String? = nil) {
        self.ok = ok
        self.preview = preview
        self.full = full
        self.hasNewlines = hasNewlines
        self.ranOn = ranOn
        self.ranOnIdentifier = ranOnIdentifier
        self.scale = scale
        self.forceExpanded = forceExpanded
        self.stepIdentifier = stepIdentifier
        _expanded = State(initialValue: initialExpanded)
    }

    private var isExpanded: Bool { expanded || forceExpanded }
    private var canExpand: Bool { hasNewlines || isTruncated }

    public var body: some View {
        Group {
            if isExpanded {
                expandedRow
            } else if canExpand {
                Button(action: toggle) {
                    collapsedContent(showChevron: true)
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    hovering = inside
                    setCursor(pointing: inside)
                }
                .onDisappear {
                    hovering = false
                    setCursor(pointing: false)
                }
                .accessibilityHint("Shows the full command")
                #if canImport(AppKit)
                .help("Show full command")
                #endif
            } else {
                collapsedContent(showChevron: false)
            }
        }
        .font(.system(size: ChatSystemRowMetrics.fontSize * scale))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .modifier(OptionalAccessibilityID(stepIdentifier))
        .onChange(of: isExpanded) { _, nowExpanded in
            if nowExpanded {
                hovering = false
                setCursor(pointing: false)
            }
        }
        .onDisappear { setCursor(pointing: false) }
    }

    private func collapsedContent(showChevron: Bool) -> some View {
        HStack(spacing: ChatSystemRowMetrics.spacing) {
            ChatStepIcon(ok)
            if showChevron {
                measuredPreview
            } else {
                measuredPreview.textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if let ranOn {
                Text(ranOn)
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
                    .modifier(OptionalAccessibilityID(ranOnIdentifier))
            }
            if showChevron {
                Image(systemName: SharedSymbols.chevron)
                    .font(.system(size: ChatSystemRowMetrics.chevronSize * scale, weight: .semibold))
                    .opacity(hovering ? 0.9 : 0.45)
            }
        }
        .contentShape(Rectangle())
    }

    private var expandedRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: ChatSystemRowMetrics.spacing) {
                ChatStepIcon(ok)
                    .padding(.top, 2 * scale)
                full
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !forceExpanded {
                    Button(action: toggle) {
                        Image(systemName: SharedSymbols.chevron)
                            .font(.system(size: ChatSystemRowMetrics.chevronSize * scale, weight: .semibold))
                            .rotationEffect(.degrees(90))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2 * scale)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                            #else
                            .frame(width: 20, height: 20, alignment: .topTrailing)
                            #endif
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { setCursor(pointing: $0) }
                    .onDisappear { setCursor(pointing: false) }
                    .accessibilityLabel("Collapse command")
                    #if canImport(AppKit)
                    .help("Collapse command")
                    #endif
                }
            }
            if let ranOn {
                Text(ranOn)
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, (12 + ChatSystemRowMetrics.spacing) * scale)
                    .modifier(OptionalAccessibilityID(ranOnIdentifier))
            }
        }
    }

    private var measuredPreview: some View {
        preview
            .lineLimit(1)
            .truncationMode(.tail)
            .background(
                GeometryReader { shown in
                    preview
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .background(
                            GeometryReader { natural in
                                Color.clear.preference(
                                    key: ToolStepTruncationKey.self,
                                    value: natural.size.width > shown.size.width + 0.5
                                )
                            }
                        )
                        .hidden()
                }
            )
            .onPreferenceChange(ToolStepTruncationKey.self) { truncated in
                if isTruncated != truncated { isTruncated = truncated }
            }
    }

    private func toggle() {
        if reduceMotion {
            expanded.toggle()
        } else {
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        }
    }

    private func setCursor(pointing: Bool) {
        #if canImport(AppKit)
        if pointing, !cursorPushed {
            NSCursor.pointingHand.push()
            cursorPushed = true
        } else if !pointing, cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        #endif
    }
}
#endif
