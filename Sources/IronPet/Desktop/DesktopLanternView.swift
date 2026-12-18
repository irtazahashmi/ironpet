import AppKit
import IronPetCore
import SwiftUI

/// The helper's companion beside the pet: a flame, star or heart. The pet is not drawn here and does not move: the companion is a small
/// window at its side, so it works for every pet. It follows `DesktopLantern.flame` and animates only when the value changes.
struct DesktopLanternView: View {
    @ObservedObject var model: DesktopAgentPillModel
    var companion = Config.DesktopCompanion.flame
    var reduceMotion = false

    var body: some View {
        let flame = model.flame
        CompanionDrawing(companion: companion, flame: flame)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: flame.height)
            .animation(.easeInOut(duration: 0.15), value: flame.mode)
            .accessibilityHidden(true)
    }
}

/// The companion's window: beside the pet, click-through, left out of screenshots, hidden when there is nothing to show.
@MainActor
final class DesktopLanternPanel {
    private let panel: NSPanel
    private let model: DesktopAgentPillModel
    private let host: NSHostingView<DesktopLanternView>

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
        host = NSHostingView(rootView: DesktopLanternView(model: model, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
        panel.contentView = host
    }

    /// Where the companion rests, in screen coordinates (AppKit, origin at the bottom left).
    static func restingPoint(near pet: CGRect) -> CGPoint {
        let origin = windowOrigin(near: pet)
        return CGPoint(x: origin.x + 18, y: origin.y + 14)
    }

    private static func windowOrigin(near pet: CGRect) -> CGPoint { CGPoint(x: pet.maxX - 14, y: pet.minY + 4) }

    /// Puts the companion at the pet's lower right, or hides it. Called on each state change, never on a timer.
    func update(near pet: CGRect, companion: Config.DesktopCompanion) {
        if host.rootView.companion != companion { host.rootView.companion = companion }
        guard model.flame.mode != .hidden || model.presence == .failed else { return panel.orderOut(nil) }
        panel.setFrameOrigin(Self.windowOrigin(near: pet))
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
    var windowNumber: Int { panel.windowNumber }
}
