import AppKit
import IronPetCore
import SwiftUI

/// The lantern the pet holds while the desktop agent works. The pet is not drawn here and does not move: the lantern is a small window at
/// its side, so it works for every pet. Its flame follows `DesktopLantern.flame` and animates only when the value changes.
struct DesktopLanternView: View {
    @ObservedObject var model: DesktopAgentPillModel
    var reduceMotion = false

    var body: some View {
        let flame = model.flame
        let color: Color = flame.mode == .blue ? .blue : .orange
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(white: 0.16)).frame(width: 22, height: 28)
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            if flame.mode != .out && flame.mode != .hidden {
                Image(systemName: "flame.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(color)
                    .scaleEffect(0.5 + flame.height * 0.9, anchor: .bottom)
                    .shadow(color: color.opacity(0.8), radius: 4 + 4 * flame.height)
                    .offset(y: 2)
            } else {
                Image(systemName: "smoke").font(.system(size: 12)).foregroundStyle(Color.gray.opacity(0.7))
            }
        }
        .frame(width: 36, height: 44)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: flame.height)
        .animation(.easeInOut(duration: 0.15), value: flame.mode)
        .accessibilityHidden(true)
    }
}

/// The lantern's window: beside the pet, click-through, left out of screenshots, hidden when there is nothing to show.
@MainActor
final class DesktopLanternPanel {
    private let panel: NSPanel
    private let model: DesktopAgentPillModel

    init(model: DesktopAgentPillModel) {
        self.model = model
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 36, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: DesktopLanternView(model: model, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    }

    /// Puts the lantern at the pet's lower right, or hides it. Called on each state change, never on a timer.
    func update(near pet: CGRect) {
        guard model.flame.mode != .hidden || model.presence == .failed else { return panel.orderOut(nil) }
        panel.setFrameOrigin(CGPoint(x: pet.maxX - 14, y: pet.minY + 4))
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
    var windowNumber: Int { panel.windowNumber }
}
