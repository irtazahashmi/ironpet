import AppKit
import IronPetCore

/// Each ironpet window says what it is when it is created: a covering window (the main window with Chat, Settings, the Helper log,
/// onboarding) hides what is behind it, a pass-through one (the pet, the flame's overlay, the avatar, the cards, the chip, the bubble)
/// takes no mouse and does not. The helper reads this by window number, never from a size or a layer. A window nobody registered counts
/// as pass-through, and the helper logs it once.
@MainActor
package final class OwnWindowRegistry {
    package static let shared = OwnWindowRegistry()

    private struct Entry {
        weak var window: NSWindow?
        let name: String
        let role: DesktopOwnWindowRole
        let hide: (() -> Void)?
    }

    private var entries: [Entry] = []
    private var hiddenByHelper: [Weak] = []
    private var observer: NSObjectProtocol?

    private struct Weak { weak var window: NSWindow? }

    package init() {}

    /// `hide` is how this window goes away for the helper: `IronPetPanel` passes its `autoHide()`. Without one the window is ordered
    /// out and ordered back in when ironpet becomes the active app again.
    package func register(_ window: NSWindow, name: String, role: DesktopOwnWindowRole, hide: (() -> Void)? = nil) {
        entries.removeAll { $0.window == nil || $0.window === window }
        entries.append(Entry(window: window, name: name, role: role, hide: hide))
    }

    /// The registered windows that are on the screen now, with their window numbers.
    package func windows() -> [DesktopOwnWindow] {
        entries.compactMap { entry in
            guard let window = entry.window, window.windowNumber > 0 else { return nil }
            return DesktopOwnWindow(number: UInt32(window.windowNumber), name: entry.name, role: entry.role)
        }
    }

    /// The covering windows that are minimised (`minimised` true) or on screen (false).
    package func coveringWindows(minimised: Bool) -> [NSWindow] {
        entries.compactMap { entry in
            guard entry.role == .covering, let window = entry.window else { return nil }
            return (minimised ? window.isMiniaturized : window.isVisible) ? window : nil
        }
    }

    package func hasCoveringWindow(minimised: Bool) -> Bool { !coveringWindows(minimised: minimised).isEmpty }

    /// Hides the covering window with this number. True when one was found.
    @discardableResult
    package func hide(number: UInt32) -> Bool {
        guard let entry = entries.first(where: { $0.window.map { UInt32(max(0, $0.windowNumber)) } == number && $0.role == .covering }),
              let window = entry.window else { return false }
        if let hide = entry.hide {
            hide()
        } else {
            window.orderOut(nil)
            hiddenByHelper.removeAll { $0.window == nil }
            hiddenByHelper.append(Weak(window: window))
            watchActivation()
        }
        return true
    }

    private func watchActivation() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.bringBack() }
        }
    }

    private func bringBack() {
        let windows = hiddenByHelper.compactMap(\.window)
        hiddenByHelper = []
        for window in windows { window.orderFront(nil) }
    }
}

extension Notification.Name {
    /// Posted on the main queue with a Bool: the helper's own pointer events started (true) or ended (false).
    package static let desktopPointerBusyChanged = Notification.Name("ironpet.desktopPointerBusyChanged")
}
