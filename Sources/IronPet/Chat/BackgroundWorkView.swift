import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// The capsule above the message field. It shows what runs in the background and opens the list as a popover.
struct BackgroundCapsuleButton: View {
    @ObservedObject var session: ChatViewModel
    @State private var open = false
    @State private var clickGuard = PopoverClickGuard()
    @Environment(\.textScale) private var textScale
    @Environment(\.colorScheme) private var colorScheme

    /// The list is an `NSPopover` shown from an AppKit view that has the pill's own frame, not a SwiftUI `.popover`. The capsule sits in a
    /// safe-area bar, and SwiftUI computed the anchor rect of a popover there in the wrong space: the list covered the message field and its
    /// arrow pointed below the window. `.maxY` puts the arrow on the pill's top edge, so the list opens above the pill. AppKit flips it
    /// below only when there is no room above.
    static let preferredEdge: NSRectEdge = .maxY

    var body: some View {
        Button { if !clickGuard.consumesToggle() { open.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).scaledFont(11, weight: .semibold)
                Text(label).scaledFont(12, weight: .medium)
                Image(systemName: "chevron.up").scaledFont(9, weight: .bold).rotationEffect(.degrees(open ? 180 : 0))
            }
            .foregroundStyle(open ? Color.white : tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(open ? Color.accentColor : tint.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.45)))
            .contentShape(Capsule())
            .background(PopoverAnchor(isPresented: $open, edge: Self.preferredEdge, clickGuard: clickGuard) {
                BackgroundPopover(session: session)
                    .environment(\.textScale, textScale)
                    .environment(\.colorScheme, colorScheme)
            })
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .accessibilityLabel("Background work, \(label)")
        .accessibilityIdentifier("background-capsule")
        .onChange(of: open) { _, isOpen in if isOpen { session.openBackground() } else { session.closeBackground() } }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
    }

    private var visible: Bool { session.backgroundIndicator.isVisible }

    private var label: String {
        switch session.backgroundIndicator {
        case .idle: return "Nothing running"
        case .running(let count): return "\(count) running"
        case .waiting(let count): return "\(count) waiting for approval"
        case .failed(let count): return "\(count) failed"
        }
    }

    private var symbol: String {
        switch session.backgroundIndicator {
        case .idle: return "square.stack.3d.up"
        case .running: return "arrow.triangle.2.circlepath"
        case .waiting: return "hand.raised.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    private var tint: Color {
        switch session.backgroundIndicator {
        case .idle: return .secondary
        case .running: return .accentColor
        case .waiting: return .orange
        case .failed: return .red
        }
    }
}

/// A transient popover closes on the mouse-down of a click on its own anchor, and the button then toggles on the mouse-up and would reopen
/// it. The coordinator calls `noteDismissedByClickOnAnchor()` for that close, and the button skips the toggle that follows.
final class PopoverClickGuard {
    private var dismissedAt: Date?

    func noteDismissedByClickOnAnchor(now: Date = Date()) { dismissedAt = now }

    /// True once after a click on the anchor closed the popover, and only within a second of that close.
    func consumesToggle(now: Date = Date()) -> Bool {
        defer { dismissedAt = nil }
        guard let dismissedAt else { return false }
        return now.timeIntervalSince(dismissedAt) < 1
    }
}

/// Shows `content` in an `NSPopover` anchored to this view's bounds while `isPresented` is true. A dismissal by the system (a click outside,
/// Escape) sets `isPresented` back to false.
struct PopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let edge: NSRectEdge
    var clickGuard: PopoverClickGuard?
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isPresented = $isPresented
        coordinator.anchorView = view
        coordinator.clickGuard = clickGuard
        if isPresented {
            if let popover = coordinator.popover, popover.isShown {
                (popover.contentViewController as? NSHostingController<Content>)?.rootView = content()
            } else if view.window != nil {
                let controller = NSHostingController(rootView: content())
                controller.sizingOptions = .preferredContentSize
                let popover = NSPopover()
                popover.behavior = .transient
                popover.contentViewController = controller
                popover.delegate = coordinator
                coordinator.popover = popover
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: edge)
            }
        } else if let popover = coordinator.popover {
            coordinator.popover = nil
            popover.delegate = nil
            popover.close()
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.popover?.delegate = nil
        coordinator.popover?.close()
        coordinator.popover = nil
    }

    final class Coordinator: NSObject, NSPopoverDelegate {
        var popover: NSPopover?
        var isPresented: Binding<Bool> = .constant(false)
        weak var anchorView: NSView?
        var clickGuard: PopoverClickGuard?

        /// Runs inside the mouse-down that dismissed the popover, while `NSApp.currentEvent` is still that click.
        func popoverWillClose(_ notification: Notification) {
            if let event = NSApp?.currentEvent, event.type == .leftMouseDown, let view = anchorView, event.window === view.window,
               view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                clickGuard?.noteDismissedByClickOnAnchor()
            }
        }

        func popoverDidClose(_ notification: Notification) {
            popover = nil
            isPresented.wrappedValue = false
        }
    }
}

/// The popover: one row per item, each opening in place.
struct BackgroundPopover: View {
    @ObservedObject var session: ChatViewModel
    @State private var expanded: Set<String>
    @State private var listHeight: CGFloat = 0

    init(session: ChatViewModel, expanded: Set<String> = []) {
        self.session = session
        _expanded = State(initialValue: expanded)
    }

    private var summary: String {
        let running = session.background.filter { $0.state == .running }.count
        let waiting = session.background.filter { $0.state == .waiting }.count
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        return parts.joined(separator: ", ")
    }

    private var hasFinished: Bool { session.background.contains { $0.state.isFinished } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Background work").scaledFont(13, weight: .semibold)
                if !summary.isEmpty { Text(summary).scaledFont(12).foregroundStyle(.secondary) }
                Spacer()
                if hasFinished {
                    Button("Clear finished") { session.clearFinishedBackground() }
                        .buttonStyle(.plain)
                        .scaledFont(12)
                        .foregroundStyle(Color.accentColor)
                        .pointerCursor()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            if session.background.isEmpty {
                Text(session.backgroundIdleSummary)
                    .scaledFont(12)
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(session.background) { item in
                            BackgroundRow(item: item, isOpen: expanded.contains(item.id),
                                          toggle: { if !expanded.insert(item.id).inserted { expanded.remove(item.id) } },
                                          stop: { session.stopBackground(item.id) })
                        }
                    }
                    .padding(6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                // A popover proposes no height to a ScrollView, so size it to its rows. Without this the first row sits above the visible area.
                .frame(height: min(max(listHeight, 1), 420))
            }
        }
        .frame(width: 380)
    }
}

private struct BackgroundRow: View {
    let item: BackgroundItem
    let isOpen: Bool
    let toggle: () -> Void
    let stop: () -> Void

    private var subtitle: String? {
        BackgroundWorkStyle.subtitle(state: item.state.rawValue, now: item.now, waitingFor: item.waitingFor, result: item.result, steps: item.steps,
                                     kind: item.kind.rawValue)
    }

    private var subtitleColor: Color {
        switch item.state {
        case .done: return .green
        case .failed: return .red
        case .waiting: return .orange
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: BackgroundWorkStyle.kindSymbol(item.kind.rawValue))
                        .scaledFont(12)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).scaledFont(13, weight: .medium).lineLimit(1)
                        if let subtitle {
                            Text(subtitle).scaledFont(11).foregroundStyle(subtitleColor).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(BackgroundWorkStyle.elapsed(item.elapsed(at: context.date)))
                            .scaledFont(11, monospacedDigit: true)
                            .foregroundStyle(.secondary)
                    }
                    stateGlyph
                    Image(systemName: "chevron.right").scaledFont(9, weight: .semibold).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .accessibilityIdentifier("background-row-\(item.id)")
            if isOpen { details }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isOpen ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var stateGlyph: some View {
        switch item.state {
        case .running: ProgressView().controlSize(.mini)
        case .waiting: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).scaledFont(11)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).scaledFont(12)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).scaledFont(12)
        case .stopped, .ended: Image(systemName: "stop.circle").foregroundStyle(.secondary).scaledFont(12)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let waiting = item.waitingFor {
                Text("Waiting for: \(waiting)").scaledFont(11).foregroundStyle(.orange)
            }
            if !item.lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(item.lines.suffix(8).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .scaledFont(11, design: item.kind == .shell || item.kind == .monitor ? .monospaced : .default)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                        Divider()
                    }
                }
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                if let path = item.outputFile {
                    Button("Open output file") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor).scaledFont(11).pointerCursor()
                }
                Spacer()
                if item.stoppable {
                    Button(action: stop) { Label("Stop", systemImage: "stop.fill").scaledFont(11) }
                        .buttonStyle(.bordered).controlSize(.small).tint(.red).pointerCursor()
                } else if !item.state.isFinished, let hint = item.stopHint {
                    Text(hint).scaledFont(11).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, 36)
    }
}
