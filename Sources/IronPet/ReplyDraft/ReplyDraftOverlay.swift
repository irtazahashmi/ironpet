import AppKit
import IronPetCore
import Combine
import SwiftUI
import IronPetMacServer

/// Shows the reply hotkey's progress on the message field itself: an animated border while the agent works, and a short line near
/// the field when nothing was written. The panel never takes focus from the app being written to and ignores the mouse. Esc
/// cancels while the animation shows, through a global key monitor, so the target app still receives the key too.
@MainActor
final class ReplyDraftOverlay {
    private let controller: ReplyDraftController
    private var panel: NonActivatingOverlayPanel?
    private var subscription: AnyCancellable?
    private var escMonitor: Any?
    private var dismissTask: Task<Void, Never>?

    /// How long a message stays up.
    static let messageSeconds: Double = 6
    /// How far the border sits outside the field's frame.
    static let outset: CGFloat = 3
    static let markSize: CGFloat = 36

    init(controller: ReplyDraftController) {
        self.controller = controller
        subscription = controller.$state.sink { [weak self] state in
            // `@Published` sends before it stores, so the next turn of the run loop sees the settled state.
            DispatchQueue.main.async { self?.apply(state) }
        }
    }

    private func apply(_ state: ReplyDraftController.State) {
        dismissTask?.cancel()
        switch state {
        case .idle:
            stopEscMonitor()
            panel?.orderOut(nil)
        case .working:
            startEscMonitor()
            show(AnyView(ReplyProgressView(size: Self.progressFrame(for: controller.anchorFrame).size, isMark: controller.anchorFrame == nil)),
                 frame: Self.progressFrame(for: controller.anchorFrame))
        case .message(let text):
            stopEscMonitor()
            let view = ReplyMessageView(text: text)
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            show(AnyView(view), frame: CGRect(origin: Self.messageOrigin(for: size, anchor: controller.anchorFrame), size: size))
            dismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.messageSeconds))
                guard !Task.isCancelled, let self, case .message(let shown) = controller.state, shown == text else { return }
                controller.close()
            }
        }
    }

    private func show(_ content: AnyView, frame: CGRect) {
        let panel = panel ?? NonActivatingOverlayPanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: content)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    private func startEscMonitor() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let (code, flags) = (event.keyCode, event.modifierFlags)
            Task { @MainActor in
                guard KeyboardShortcuts.combo(for: "listening.cancelReplyDraft", in: SettingsAPI.live.config)?.matches(keyCode: code, flags: flags) == true
                else { return }
                self?.controller.cancel()
            }
        }
    }

    private func stopEscMonitor() {
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        escMonitor = nil
    }

    // MARK: Placement

    /// The animation covers the field, or is a small mark by the pointer when the field's frame is unknown.
    static func progressFrame(for anchor: CGRect?, pointer: CGPoint = NSEvent.mouseLocation) -> CGRect {
        if let anchor { return anchor.insetBy(dx: -outset, dy: -outset) }
        return CGRect(x: pointer.x + 12, y: pointer.y - markSize - 12, width: markSize, height: markSize)
    }

    /// The message goes just below the field, above it when there is no room below, and by the pointer without a field frame.
    static func messageOrigin(for size: CGSize, anchor: CGRect?, pointer: CGPoint = NSEvent.mouseLocation) -> CGPoint {
        let gap: CGFloat = 6
        let reference = anchor ?? CGRect(origin: pointer, size: .zero)
        let screen = NSScreen.screens.first { $0.frame.intersects(reference) || $0.frame.contains(pointer) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = CGPoint(x: reference.minX, y: reference.minY - size.height - gap)
        if origin.y < bounds.minY { origin.y = reference.maxY + gap }
        origin.x = min(max(origin.x, bounds.minX + 8), max(bounds.minX + 8, bounds.maxX - size.width - 8))
        origin.y = min(max(origin.y, bounds.minY + 8), max(bounds.minY + 8, bounds.maxY - size.height - 8))
        return origin
    }
}

/// A panel that is only drawn on: it cannot become key or main and passes every click through.
private final class NonActivatingOverlayPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A moving gradient border on the field's frame, or a small spinning mark when there is no frame. It is still under Reduce Motion.
struct ReplyProgressView: View {
    let size: CGSize
    var isMark = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let colors: [Color] = [.blue, .purple, .pink, .orange, .blue]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let angle = reduceMotion ? 0 : (context.date.timeIntervalSinceReferenceDate * 120).truncatingRemainder(dividingBy: 360)
            let gradient = AngularGradient(colors: Self.colors, center: .center, angle: .degrees(angle))
            if isMark {
                Circle().strokeBorder(gradient, lineWidth: 3)
                    .padding(4)
                    .background(Circle().fill(.ultraThinMaterial))
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(gradient, lineWidth: 2.5)
                    .shadow(color: .purple.opacity(0.35), radius: 6)
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityHidden(true)
    }
}

/// The short line near the field.
struct ReplyMessageView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 300, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
            .padding(1)
    }
}
