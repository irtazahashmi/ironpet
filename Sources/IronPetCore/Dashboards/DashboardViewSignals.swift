import Foundation

/// One change signal per dashboard, for the page that has that dashboard open. It fires when the view of that dashboard may differ:
/// its data, script, manifest or approval changed, a source it reads changed, its instance drew something new, or the host's view
/// changed. A change to another dashboard does not fire it. A change to the list itself (a dashboard added or removed) fires every one.
@MainActor
package final class DashboardViewSignals {
    private var signals: [String: ChangeSignal] = [:]

    package init() {}

    /// The signal of dashboard `id`. The same object comes back for the same id.
    package func signal(_ id: String) -> ChangeSignal {
        if let existing = signals[id] { return existing }
        let created = ChangeSignal()
        signals[id] = created
        return created
    }

    package func send(_ id: String) { signals[id]?.send() }

    package func sendAll() { for signal in Array(signals.values) { signal.send() } }
}
