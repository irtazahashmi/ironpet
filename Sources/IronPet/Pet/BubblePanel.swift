import AppKit
import Combine
import IronPetCore
import SwiftUI

/// Transparent, non-activating panel beside the pet that holds the bubble stack.
/// It takes the keyboard only for the meeting notes, on a click, so the frontmost app stays active.
@MainActor
final class BubblePanel {
    let panel: NSPanel
    private let store: BubbleStore
    private let host: NSHostingView<BubbleStackView>
    private var anchor: CGRect = .zero
    private var changeToken: ChangeToken?
    private var timer: Timer?

    /// Hidden while the chat or a main section of the ironpet window is open; bubbles wait until it closes.
    var isSuppressed = false {
        didSet { if isSuppressed != oldValue { update() } }
    }

    init(store: BubbleStore, keepOnTop: Bool = true, meetings: @escaping () -> MeetingsAPI? = { nil }) {
        self.store = store
        let window = BubbleWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.canBecomeKeyWhen = { [weak store] in store?.bubbles.contains { $0.contentKind == .meeting } ?? false }
        window.becomesKeyOnlyIfNeeded = true
        panel = window
        OwnWindowRegistry.shared.register(window, name: "bubbles", role: .passThrough)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        PetController.applyKeepOnTop(keepOnTop, to: panel)
        panel.hidesOnDeactivate = false
        host = FirstMouseHostingView(rootView: BubbleStackView(api: BubblesAPI(store: store), meetings: meetings))
        panel.contentView = host
        // The signal fires before `bubbles` changes, so the panel reads the store one main-actor turn later.
        changeToken = store.changes.observe { [weak self] in
            DispatchQueue.main.async {
                self?.update()
                // SwiftUI lays out the new bubbles a moment later; size the panel again once it has.
                DispatchQueue.main.async { self?.update() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak store] _ in
            MainActor.assumeIsolated {
                store?.sweep()
                // A bubble with live content changes height without the stack changing.
                if let self, self.panel.isVisible, abs(self.host.fittingSize.height - self.panel.frame.height) > 0.5 { self.update() }
            }
        }
    }

    /// Bubbles follow the pet's `window.keepOnTop`.
    func setKeepOnTop(_ keepOnTop: Bool) { PetController.applyKeepOnTop(keepOnTop, to: panel) }

    func follow(_ petFrame: CGRect) {
        guard petFrame != anchor else { return }
        anchor = petFrame
        update()
    }

    private func update() {
        guard !store.bubbles.isEmpty, !isSuppressed, anchor != .zero else {
            panel.orderOut(nil)
            return
        }
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let petOnLeft = anchor.midX < screen.midX
        if store.petOnLeft != petOnLeft { store.petOnLeft = petOnLeft }
        let size = host.fittingSize
        // The tail tip sits `tailFromBottom` above the panel's bottom edge; aim it at the pet's head.
        var origin = CGPoint(x: petOnLeft ? anchor.maxX - 22 : anchor.minX - size.width + 22,
                             y: anchor.minY + anchor.height * 0.62 - BubbleStackView.tailFromBottom)
        origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
        origin.y = min(max(origin.y, screen.minY), screen.maxY - size.height)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }
}

/// A borderless panel is never key by default. This one can be key while the meeting bubble is shown,
/// so its notes field takes typing. Esc does nothing, because `NSPanel` would close the bubble.
final class BubbleWindow: NSPanel {
    var canBecomeKeyWhen: () -> Bool = { false }
    override var canBecomeKey: Bool { canBecomeKeyWhen() }
    override func cancelOperation(_ sender: Any?) {}
}

/// Buttons in a panel that never becomes key must respond to the first click.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
