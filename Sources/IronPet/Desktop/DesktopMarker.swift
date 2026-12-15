import AppKit
import IronPetCore

/// The orange dot that moves to the element the desktop agent is about to act on. It ignores the mouse and never takes focus.
@MainActor
final class DesktopMarker {
    private var panel: NSPanel?
    private let size: CGFloat = 26

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let dot = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = size / 2
        dot.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.55).cgColor
        dot.layer?.borderColor = NSColor.white.cgColor
        dot.layer?.borderWidth = 2
        panel.contentView = dot
        return panel
    }

    /// Moves to a screen point in accessibility coordinates: points, origin at the top-left of the main display.
    func move(to point: DesktopPoint?) {
        guard let point else { return hide() }
        let panel = self.panel ?? make()
        self.panel = panel
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let target = NSRect(x: point.x - size / 2, y: mainHeight - point.y - size / 2, width: size, height: size)
        guard panel.isVisible else {
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            panel.animator().setFrame(target, display: true)
        }
    }

    func hide() { panel?.orderOut(nil) }
}
