import Foundation
import IronPetKit

/// Logs the open alerts of this Mac (`SignalStore`) into the change log, so a paired phone shows them with the Mac away
/// (`SyncLog.alert`), and closes the alerts a phone dismissed.
///
/// An alert is a row with a title, a subtitle, a label, a symbol, a mood and a link. A change of the store schedules one pass after
/// `delay`, and a burst makes one write. A pass logs an alert only when something its row draws changed, and logs a delete for each alert
/// that closed. A deleted alert keeps only its tombstone (`SyncLog.pruneEnded`), and the log holds at most `SyncLog.maxAlerts` open
/// alerts, the number `SignalStore` keeps, so the log grows with the alerts of the moment and not with their history.
@MainActor
package final class AlertLog {
    private let database: Database
    private let store: SignalStore
    private let delay: Duration
    private var token: ChangeToken?
    private var pending: Task<Void, Never>?
    /// What each logged alert looked like when it was logged, without its date (`SyncLog.alertContent`). Empty until the first pass,
    /// which also deletes the alerts of an earlier run that are not open now.
    private var logged: [String: String] = [:]
    private var settled = false
    /// How a dismissal closes an alert. The app sets `AlertsAPI.dismiss`, which also refuses the request behind a permission alert, as a
    /// dismissal from the phone's live screen did. Without it the alert leaves the store.
    package var dismiss: ((String) -> Void)?

    /// `delay` is shorter than the phone's wait after an `alerts.changed` event (500 ms), so the phone's sync finds the change logged.
    package init(database: Database, store: SignalStore, delay: Duration = .milliseconds(250)) {
        self.database = database
        self.store = store
        self.delay = delay
    }

    package func start() {
        guard token == nil else { return }
        // The signal fires before the store changes, so the pass runs after the change.
        token = store.changes.observe { [weak self] in self?.schedule() }
        schedule()
    }

    package func stop() {
        token = nil
        pending?.cancel()
        pending = nil
    }

    private func schedule() {
        guard pending == nil else { return }
        let wait = delay
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.flush()
        }
    }

    /// Logs what changed since the last pass. Public to the package for tests, which do not wait for the delay.
    package func flush() {
        guard let node = NodeIdentity.nodeID(in: database) else { return }
        let alerts = store.signals.prefix(SyncLog.maxAlerts).map(Self.dto)
        let current = Set(alerts.map(\.id))
        let changed = alerts.filter { logged[$0.id] != SyncLog.alertContent($0) }
        let ended = Set(logged.keys).subtracting(current)
        if settled, changed.isEmpty, ended.isEmpty { return }
        do {
            let contents = try database.write { db -> [String: String] in
                var contents: [String: String] = [:]
                for alert in changed {
                    try SyncLog.logAlert(db, alert, node: node)
                    contents[alert.id] = SyncLog.alertContent(alert)
                }
                // The first pass finds the alerts an earlier run logged, which this run does not know of.
                let gone = settled ? ended : Set(try SyncLog.loggedAlerts(db, node: node)).subtracting(current)
                for id in gone { try SyncLog.logDelete(db, SyncLog.alert, SyncLog.alertID(node: node, alert: id), agent: nil) }
                try SyncLog.pruneEnded(db, SyncLog.alert)
                return contents
            }
            for (id, content) in contents { logged[id] = content }
            logged = logged.filter { current.contains($0.key) }
            settled = true
        } catch {
            NSLog("ironpet: cannot log the alerts: \(error.localizedDescription)")
        }
    }

    /// Closes the open alerts a phone dismissed, after a sync brought its deletes. It logs the alerts that changed first, so an alert an
    /// automation raised again after the dismissal is logged above the delete and stays. Returns the ids it closed.
    @discardableResult
    package func applyDismissals() -> [String] {
        flush()
        guard let node = NodeIdentity.nodeID(in: database),
              let dismissed = try? database.read({ try SyncLog.dismissedAlerts($0, node: node) }), !dismissed.isEmpty else { return [] }
        let open = Set(store.signals.map(\.id))
        let closing = dismissed.filter { open.contains($0) }
        for id in closing {
            // Forgotten at once, so the same alert raised again before the next pass is logged whole above the delete.
            logged[id] = nil
            if let dismiss { dismiss(id) } else { store.dismiss(id) }
        }
        return closing
    }

    package static func dto(_ signal: Signal) -> RemoteAlert {
        RemoteAlert(id: signal.id, title: signal.title, subtitle: signal.subtitle, label: signal.label, symbol: signal.symbol, mood: signal.mood.rawValue,
                    date: signal.date, canAsk: signal.ask != nil, url: signal.url?.absoluteString, detail: nil)
    }
}
