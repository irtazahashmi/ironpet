import AppKit
import IronPetCore
import SwiftUI

/// The card next to the avatar: a question with its buttons, or why a request failed. Light and dark. Only the card takes clicks.
struct DesktopCardView: View {
    var card: DesktopCard
    var onYes: () -> Void = {}
    var onNo: () -> Void = {}
    var onSettings: () -> Void = {}
    var onDismiss: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    private var blue: Color { Color(red: 0.04, green: 0.52, blue: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(card.text)
                .font(.system(size: DesktopCard.questionFontSize))
                .foregroundStyle(.primary)
                .lineLimit(6)
                .fixedSize(horizontal: false, vertical: true)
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
        .contentShape(Rectangle())
        .onTapGesture { if card.kind == .failure { onDismiss() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.kind == .failure ? "Desktop helper failed: \(card.text)" : "Desktop helper asks: \(card.text)")
    }

    private func run(_ button: DesktopCard.Button) {
        switch button.role {
        case .yes: onYes()
        case .no: onNo()
        case .settings: onSettings()
        }
    }
}

/// The card's window: borderless, above other windows and beside the avatar. It never takes focus, so the app being operated keeps it.
@MainActor
final class DesktopCardPanel {
    let panel: NSPanel
    private let host: NSHostingView<DesktopCardView>
    private let model: DesktopAvatarModel
    private var fading = false

    init(model: DesktopAvatarModel) {
        self.model = model
        panel = NonKeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        host = NSHostingView(rootView: DesktopCardView(card: DesktopCard.question("")))
        panel.contentView = host
    }

    /// Shows `card` beside the avatar, never over `avoid` (the target's frame, Cocoa coordinates), on the avatar's display.
    func present(_ card: DesktopCard, near avatar: CGRect, avoid: CGRect? = nil) {
        fading = false
        panel.animator().alphaValue = 1
        panel.alphaValue = 1
        host.rootView = DesktopCardView(card: card, onYes: model.onYes, onNo: model.onNo, onSettings: model.onSettings, onDismiss: model.onDismissCard)
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        func rect(_ r: CGRect) -> DesktopRect { DesktopRect(x: r.minX, y: r.minY, width: r.width, height: r.height) }
        let frame = DesktopCardPlacement.frame(size: (size.width, size.height), anchor: rect(avatar), target: avoid.map(rect),
                                               screens: NSScreen.screens.map { rect($0.visibleFrame) })
        panel.setFrame(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height), display: true)
        panel.orderFrontRegardless()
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
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    func hide() {
        fading = false
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    var isVisible: Bool { panel.isVisible && !fading }
}

private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}
