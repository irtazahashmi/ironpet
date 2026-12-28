import AppKit
import CoreGraphics
import IronPetCore

/// The user's own keyboard and mouse while the desktop agent runs. A listen-only event tap on the main run loop reports each key press, click,
/// scroll and pointer move, so a key or a move of the user's pauses the agent and Esc twice stops it. The tap sees no event the agent posts
/// itself: those carry `DesktopInputGuard.ownEventMarker` and the agent ignores them. It needs the Input Monitoring permission, which macOS
/// attributes to the app that started the server.
@MainActor
package final class MacInputMonitor {
    package typealias Sink = @MainActor (DesktopInputGuard.Event, Int64) -> Void

    private let sink: Sink
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var last: CGPoint?

    package init(sink: @escaping Sink) { self.sink = sink }

    package var isRunning: Bool { tap != nil }

    /// Starts the tap. False when macOS refuses it (no permission): the agent still runs, and only the user's input does not pause it.
    @discardableResult
    package func start() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<MacInputMonitor>.fromOpaque(refcon).takeUnretainedValue()
            // A disabled-tap notice carries no real event, so its fields are never read.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                MainActor.assumeIsolated { monitor.handle(type, code: 0, userData: 0, point: .zero) }
                return Unmanaged.passUnretained(event)
            }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let user = event.getIntegerValueField(.eventSourceUserData)
            let point = event.location
            MainActor.assumeIsolated { monitor.handle(type, code: code, userData: user, point: point) }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
                                          callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    package func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        source = nil
        tap = nil
        last = nil
    }

    private func handle(_ type: CGEventType, code: Int64, userData: Int64, point: CGPoint) {
        switch type {
        case .keyDown:
            sink(.key(code: UInt16(truncatingIfNeeded: code)), userData)
        case .mouseMoved:
            if userData == DesktopInputGuard.ownEventMarker {
                last = nil
                sink(.mouseMoved(distance: 0), userData)
                return
            }
            let distance = last.map { hypot(point.x - $0.x, point.y - $0.y) } ?? 0
            last = point
            sink(.mouseMoved(distance: distance), userData)
        case .scrollWheel:
            sink(.scroll, userData)
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        default:
            sink(.mouseDown, userData)
        }
    }
}
