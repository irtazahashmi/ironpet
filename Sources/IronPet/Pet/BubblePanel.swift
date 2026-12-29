import AppKit
import Combine
import IronPetCore
import IronPetMacServer
import SwiftUI

/// Transparent, non-activating panel beside the pet that holds the bubble stack.
/// It takes the keyboard only for the meeting notes, on a click, so the frontmost app stays active.
@MainActor
final class BubblePanel {
    let panel: NSPanel
    private let store: BubbleStore
    private let host: NSHostingView<BubbleStackView>
    private var anchor: CGRect = .zero
    private var anchoredToMenuBar = false
    private var changeToken: ChangeToken?
    /// Expires bubbles and follows content height. Runs only while a bubble is listed.
    private var sweep: RepeatingJob?

    /// The chat the ironpet window shows now. Bubbles that repeat it stay out of the stack and come back when it closes.
    var openChat: OpenChat? {
        didSet {
            guard openChat != oldValue else { return }
            update()
            // SwiftUI lays the filtered stack out a moment later; size the panel again once it has.
            DispatchQueue.main.async { [weak self] in self?.update() }
        }
    }

    /// Where the open chat's text field is on screen. The stack keeps off it when there is room elsewhere. nil with no chat on screen.
    var avoid: CGRect? {
        didSet { if avoid != oldValue { update() } }
    }

    /// The bubbles the stack leaves out. Only changes when the set does, so SwiftUI redraws only then.
    private let filter = BubbleFilter()

    /// The ids listed in the stack now: the store's bubbles without the hidden ones.
    var shownIDs: [String] { store.bubbles.map(\.id).filter { !filter.hidden.contains($0) } }

    /// Whether the store holds any bubble, shown or hidden. Cheap enough to ask on every pet tick.
    var hasBubbles: Bool { !store.bubbles.isEmpty }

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
        host = FirstMouseHostingView(rootView: BubbleStackView(api: BubblesAPI(store: store), filter: filter, meetings: meetings))
        panel.contentView = host
        // The signal fires before `bubbles` changes, so the panel reads the store one main-actor turn later.
        changeToken = store.changes.observe { [weak self] in
            DispatchQueue.main.async {
                self?.update()
                // SwiftUI lays out the new bubbles a moment later; size the panel again once it has.
                DispatchQueue.main.async { self?.update() }
            }
        }
        sweep = RepeatingJob(BackgroundJobs.bubbleSweep) { [weak self, weak store] in
            store?.sweep()
            // A bubble with live content changes height without the stack changing.
            if let self, self.panel.isVisible, abs(self.host.fittingSize.height - self.panel.frame.height) > 0.5 { self.update() }
        }
        syncSweep()
    }

    private func syncSweep() {
        if store.bubbles.isEmpty { sweep?.stop() } else { sweep?.start() }
    }

    /// Bubbles follow the pet's `window.keepOnTop`.
    func setKeepOnTop(_ keepOnTop: Bool) { PetController.applyKeepOnTop(keepOnTop, to: panel) }

    func follow(_ targetFrame: CGRect, anchoredToMenuBar: Bool = false) {
        guard targetFrame != anchor || anchoredToMenuBar != self.anchoredToMenuBar else { return }
        anchor = targetFrame
        self.anchoredToMenuBar = anchoredToMenuBar
        update()
    }

    private func update() {
        syncSweep()
        let hidden = BubbleVisibility.hidden(store.bubbles, openChat: openChat)
        if filter.hidden != hidden { filter.hidden = hidden }
        guard store.bubbles.contains(where: { !hidden.contains($0.id) }), anchor != .zero else {
            panel.orderOut(nil)
            return
        }
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let size = host.fittingSize
        let rect = DesktopRect(x: anchor.origin.x, y: anchor.origin.y, width: anchor.width, height: anchor.height)
        let placed = BubblePlacement.place(
            anchor: anchoredToMenuBar ? .menuBar(rect) : .pet(rect),
            size: (Double(size.width), Double(size.height)),
            screen: DesktopRect(x: screen.origin.x, y: screen.origin.y, width: screen.width, height: screen.height),
            tailFromBottom: Double(BubbleStackView.tailFromBottom),
            avoid: avoid.map { DesktopRect(x: $0.origin.x, y: $0.origin.y, width: $0.width, height: $0.height) }
        )
        if store.petOnLeft != placed.petOnLeft { store.petOnLeft = placed.petOnLeft }
        if store.anchoredToMenuBar != placed.anchoredToMenuBar { store.anchoredToMenuBar = placed.anchoredToMenuBar }
        panel.setFrame(CGRect(origin: CGPoint(x: placed.originX, y: placed.originY), size: size), display: true)
        panel.orderFrontRegardless()
        dropUnaskedKeyboard()
    }

    /// AppKit gives a new window's first text field the keyboard. Only a click may do that here.
    private func dropUnaskedKeyboard() {
        if !panel.isKeyWindow, panel.firstResponder is NSText { panel.makeFirstResponder(nil) }
    }
}

/// The ids of the bubbles the stack leaves out.
@MainActor
final class BubbleFilter: ObservableObject {
    @Published var hidden: Set<String> = []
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
