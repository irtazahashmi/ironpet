import AppKit

/// Tells when the pointer enters or leaves one screen area. The helper's panels are never key and ironpet is usually not the active app,
/// so SwiftUI's `.onHover` does not fire: one global and one local `.mouseMoved` monitor compare the pointer with the area instead.
/// The monitors exist only between `start()` and `stop()`, so none runs while the helper is gone.
@MainActor
final class DesktopPointerArea {
    private let area: () -> CGRect?
    private let location: () -> CGPoint
    private let onChange: (Bool) -> Void
    private var monitors: [Any] = []
    private var started = false
    private(set) var inside = false

    /// `area` is in screen coordinates (AppKit, origin at the bottom left). Nil means the pointer is outside.
    init(area: @escaping () -> CGRect?, location: @escaping () -> CGPoint = { NSEvent.mouseLocation }, onChange: @escaping (Bool) -> Void) {
        self.area = area
        self.location = location
        self.onChange = onChange
    }

    /// Installs the monitors, once, and tests the pointer now.
    func start() {
        started = true
        if monitors.isEmpty {
            if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.update() } // the handler runs on the main thread
            }) { monitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
                MainActor.assumeIsolated { self?.update() }
                return event
            }) { monitors.append(local) }
        }
        update()
    }

    /// Removes the monitors. When the pointer was inside, `onChange(false)` runs once. `update()` does nothing until `start()` runs again.
    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        started = false
        guard inside else { return }
        inside = false
        onChange(false)
    }

    /// Tests the pointer against the area, and calls `onChange` only when it moved to the other side.
    func update() {
        guard started else { return }
        let now = area()?.contains(location()) ?? false
        guard now != inside else { return }
        inside = now
        onChange(now)
    }
}
