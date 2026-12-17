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
        LanternDrawing(flameHeight: flame.height, lit: flame.mode != .out && flame.mode != .hidden, blue: flame.mode == .blue)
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
