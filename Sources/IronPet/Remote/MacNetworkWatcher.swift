import AppKit
import Foundation
import Network

/// Tells the remote controller that the Mac's network may have changed, so it reads the addresses again.
@MainActor
protocol NetworkWatching: AnyObject {
    /// `onChange` runs on the main actor, possibly several times for one change.
    func start(onChange: @escaping @MainActor () -> Void)
}

/// Fires when `NWPathMonitor` reports a new path (an interface came up, went down or changed address) and when the Mac wakes from sleep.
@MainActor
final class MacNetworkWatcher: NetworkWatching {
    private var monitor: NWPathMonitor?
    private var wake: NSObjectProtocol?

    func start(onChange: @escaping @MainActor () -> Void) {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        // The first update is the current path, which the controller has read already. It is harmless: reads are coalesced.
        monitor.pathUpdateHandler = { _ in Task { @MainActor in onChange() } }
        monitor.start(queue: DispatchQueue(label: "ironpet.remote.network"))
        self.monitor = monitor
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in onChange() }
        }
    }

    deinit {
        monitor?.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }
}
