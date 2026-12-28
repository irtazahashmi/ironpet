import AppKit
import IronPetCore
import IronPetMacServer
import SwiftUI

/// The card next to the avatar: a question with its buttons, or why a request failed. Light and dark. Only the card takes clicks.
/// While the pointer is on it (`closeHovered`) an x shows at its top right; it hides the card and nothing else.
struct DesktopCardView: View {
    var card: DesktopCard
    /// The pointer rests on the card. The x is always laid out, so the card's size does not change with the hover.
    var closeHovered = false
    var onYes: () -> Void = {}
    var onNo: () -> Void = {}
    var onSettings: () -> Void = {}
    var onClose: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    private var blue: Color { Color(red: 0.04, green: 0.52, blue: 1) }

    var body: some View {
        if let lines = card.taskLines { taskChip(lines) } else { cardBody }
    }

    /// The running task: its words and how long it has run, with an x that is always shown.
    private func taskChip(_ lines: (task: String, running: String?)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(lines.task).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).lineLimit(1).padding(.trailing, 20)
            if let running = lines.running { Text(running).font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(width: Self.chipWidth, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.985), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .overlay(alignment: .topTrailing) { chipClose }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(lines.running.map { "Desktop helper task: \(lines.task), running \($0)" } ?? "Desktop helper task: \(lines.task)")
    }

    static let chipWidth = 250.0

    private var chipClose: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(6)
        .accessibilityLabel("Stop the task")
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(card.text)
                .font(.system(size: DesktopCard.questionFontSize))
                .foregroundStyle(.primary)
                .lineLimit(6)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, 18)
            if !card.buttons.isEmpty {
                HStack(spacing: 8) {
                    ForEach(card.buttons, id: \.title) { button in
                        Button { run(button) } label: {
                            Text(button.title).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 14).padding(.vertical, 7)
                                .frame(maxWidth: button.role == .settings ? nil : .infinity)
                                .foregroundStyle(button.role == .no ? Color.primary : Color.white)
                                .background(button.role == .no ? Color.primary.opacity(0.1) : blue, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if let hint = card.hint {
                Text(hint).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: DesktopCard.width, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.985), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .overlay(alignment: .topTrailing) { closeButton }
        .contentShape(Rectangle())
        .onTapGesture { if card.kind == .failure || card.kind == .notice { onClose() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private var label: String {
        switch card.kind {
        case .failure: return "Desktop helper failed: \(card.text)"
        case .notice: return "Desktop helper: \(card.text)"
        case .approval, .question: return "Desktop helper asks: \(card.text)"
        case .task: return "Desktop helper task: \(card.text)"
        }
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(8)
        .opacity(closeHovered ? 1 : 0)
        .allowsHitTesting(closeHovered)
        .accessibilityLabel("Close")
    }

    private func run(_ button: DesktopCard.Button) {
        switch button.role {
        case .yes: onYes()
        case .no: onNo()
        case .settings: onSettings()
        }
    }
}

/// The panel is a borderless `.nonactivatingPanel`: the first click on a button or the x must act at once.
private final class DesktopCardHostingView: NSHostingView<DesktopCardView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The card's window: borderless, above other windows and beside the avatar. It never takes focus, so the app being operated keeps it.
@MainActor
final class DesktopCardPanel {
    let panel: NSPanel
    private let host: NSHostingView<DesktopCardView>
    private let model: DesktopAvatarModel
    private var fading = false
    /// The card on show, so the view can be built again when the hover changes, without the controller.
    private var current = DesktopCard.question("")
    private var closeHovered = false
    /// What the last `present` placed the card by, so `move` can place it again without a new render.
    private var lastSize = CGSize.zero
    private var lastAvoid: CGRect?
    /// The status label under the flame (Cocoa coordinates). The card makes room for it; the label never moves for the card.
    var labelFrame: CGRect?
    /// The card always takes clicks, so its area only shows the x.
    private lazy var pointer = DesktopPointerArea(
        area: { [weak self] in
            guard let self, self.panel.isVisible else { return nil }
            return self.panel.frame
        },
        onChange: { [weak self] inside in
            self?.closeHovered = inside
            self?.render()
        })

    /// What the x does, when it is not "hide the card and tell the model": the task chip stops the task.
    private let closeAction: (() -> Void)?

    /// How the task chip registers: a covering window, so the helper hides it before a click, scroll or drag under it and the
    /// controller's timer shows it again (part AS). The x on it must keep working, so it is not pass-through.
    static let chipRole: DesktopOwnWindowRole = .covering

    init(model: DesktopAvatarModel, onClose: (() -> Void)? = nil, role: DesktopOwnWindowRole = .passThrough) {
        self.model = model
        closeAction = onClose
        panel = NonKeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        OwnWindowRegistry.shared.register(panel, name: "helper card", role: role, hide: role == .covering ? { [weak panel] in panel?.orderOut(nil); panel?.alphaValue = 1 } : nil)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.acceptsMouseMovedEvents = true
        host = DesktopCardHostingView(rootView: DesktopCardView(card: DesktopCard.question("")))
        panel.contentView = host
    }

    private func render() {
        host.rootView = DesktopCardView(card: current, closeHovered: closeHovered, onYes: model.onYes, onNo: model.onNo, onSettings: model.onSettings,
                                        onClose: { [weak self] in self?.close() })
    }

    /// Shows `card` beside the avatar, never over `avoid` (the target's frame, Cocoa coordinates), on the avatar's display.
    func present(_ card: DesktopCard, near avatar: CGRect, side: DesktopHelperSide = .right, pet: CGRect? = nil, avoid: CGRect? = nil) {
        fading = false
        panel.animator().alphaValue = 1
        panel.alphaValue = 1
        current = card
        render()
        host.layoutSubtreeIfNeeded()
        lastSize = host.fittingSize
        lastAvoid = avoid
        panel.setFrame(frame(near: avatar, side: side, pet: pet), display: true)
        panel.orderFrontRegardless()
        pointer.start()
    }

    /// Moves the card with the helper, keeping its size. It renders nothing and never shows or hides the card.
    func move(nearHelper avatar: CGRect, side: DesktopHelperSide, pet: CGRect) {
        guard panel.isVisible, lastSize != .zero else { return }
        let target = frame(near: avatar, side: side, pet: pet)
        if target != panel.frame { panel.setFrame(target, display: true) }
        pointer.update()
    }

    private func frame(near avatar: CGRect, side: DesktopHelperSide, pet: CGRect?) -> CGRect {
        func rect(_ r: CGRect) -> DesktopRect { DesktopRect(x: r.minX, y: r.minY, width: r.width, height: r.height) }
        let frame = DesktopCardPlacement.frame(size: (lastSize.width, lastSize.height), anchor: rect(avatar), target: lastAvoid.map(rect),
                                               screens: NSScreen.screens.map { rect($0.visibleFrame) }, side: side, pet: pet.map(rect),
                                               keepClear: labelFrame.map { [rect($0)] } ?? [])
        return CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
    }

    /// The x: hides the card at once, with no fade, and tells the model. The controller only drops the card; nothing else stops.
    func close() {
        if let closeAction { return closeAction() }
        hide()
        model.onCloseCard()
    }

    /// Fades the card out in `DesktopCard.fadeSeconds`, or at once with Reduce Motion.
    func fadeOut() {
        guard panel.isVisible, !fading else { return }
        fading = true
        let seconds = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : DesktopCard.fadeSeconds
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = seconds
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fading else { return }
                self.fading = false
                self.pointer.stop()
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    func hide() {
        fading = false
        panel.orderOut(nil)
        panel.alphaValue = 1
        pointer.stop()
    }

    var isVisible: Bool { panel.isVisible && !fading }

    /// For tests: the pointer area runs and the pointer is on the card.
    var pointerInside: Bool { pointer.inside }
}

private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}
