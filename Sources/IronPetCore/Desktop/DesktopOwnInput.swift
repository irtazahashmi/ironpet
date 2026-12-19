import Foundation

/// What ironpet's own posted input looks like to its own hot keys and pointer monitors. A Carbon hot key fires for a key posted
/// through the HID tap and cannot read the event's user-data field, so the poster records each key code it posts with the time, and a
/// hot-key handler asks `isOwn` first. The pointer driver sets `pointerBusy` from its first event until a moment after its last, so the
/// avatar's hover area does not take a posted click for the user's pointer arriving.
package final class DesktopOwnInput: @unchecked Sendable {
    package static let shared = DesktopOwnInput()

    /// How long a posted key counts as ironpet's own.
    package static let window: TimeInterval = 0.4
    /// How long the pointer stays busy after the last posted pointer event.
    package static let pointerTail: TimeInterval = 0.2

    private let lock = NSLock()
    private var keys: [UInt16: Date] = [:]
    private var pointerDepth = 0
    private var pointerEnded: Date?

    package init() {}

    /// Called with true when a pointer sequence begins and with false `pointerTail` after the last one ended, so a window can ignore the
    /// mouse for exactly as long as the helper's own pointer events run. May be called from any thread.
    package var pointerBusyChanged: (@Sendable (Bool) -> Void)?

    /// The poster calls this before it posts, so the hot key that fires finds the code already recorded.
    package func recordKeys(_ codes: [UInt16], at now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        for code in codes { keys[code] = now }
    }

    /// Whether a key with this code was posted by ironpet within the window before `now`.
    package func isOwn(keyCode: UInt16, at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let posted = keys[keyCode] else { return false }
        let age = now.timeIntervalSince(posted)
        return age >= 0 && age <= Self.window
    }

    package func beginPointer(at now: Date = Date()) {
        lock.lock()
        pointerDepth += 1
        let first = pointerDepth == 1
        lock.unlock()
        if first { pointerBusyChanged?(true) }
    }

    package func endPointer(at now: Date = Date()) {
        lock.lock()
        pointerDepth = max(0, pointerDepth - 1)
        pointerEnded = now
        let last = pointerDepth == 0
        lock.unlock()
        guard last, pointerBusyChanged != nil else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.pointerTail + 0.01) { [weak self] in
            guard let self, !self.pointerBusy() else { return }
            self.pointerBusyChanged?(false)
        }
    }

    /// True while a pointer sequence runs and until `pointerTail` after it ended.
    package func pointerBusy(at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if pointerDepth > 0 { return true }
        guard let ended = pointerEnded else { return false }
        return now.timeIntervalSince(ended) <= Self.pointerTail
    }

    package func reset() {
        lock.lock()
        keys = [:]
        pointerDepth = 0
        pointerEnded = nil
        lock.unlock()
    }
}
