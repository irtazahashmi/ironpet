import Foundation
import IronPetKit

/// Logs the brief and the recap of this Mac (`TodayAPI`) into the change log, so a paired phone shows them with the Mac away
/// (`SyncLog.today`).
///
/// A change of the sessions or alerts, or of the meetings (`touch`), schedules one pass after `delay`, and a burst makes one write. A
/// pass rebuilds both kinds and logs a kind only when what the screen draws changed, so the log holds one record for each kind, whose
/// fields are replaced and never appended, and nothing deletes it.
@MainActor
package final class TodayLog {
    private let database: Database
    private let today: TodayAPI
    private let delay: Duration
    private var token: ChangeToken?
    private var pending: Task<Void, Never>?
    /// What each kind looked like when it was logged (`SyncLog.todayContent`). Empty until the first pass.
    private var logged: [String: String] = [:]

    /// `delay` is shorter than the phone's wait after an event (500 ms), so the phone's sync finds the change logged.
    package init(database: Database, today: TodayAPI, delay: Duration = .milliseconds(250)) {
        self.database = database
        self.today = today
        self.delay = delay
    }

    package func start() {
        guard token == nil else { return }
        // The signal fires before the stores change, so the pass runs after the change.
        token = today.changes.observe { [weak self] in self?.schedule() }
        schedule()
    }

    package func stop() {
        token = nil
        pending?.cancel()
        pending = nil
    }

    /// Something a brief reads that `TodayAPI.changes` does not cover changed (a meeting).
    package func touch() { if token != nil { schedule() } }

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

    /// Logs the kinds that changed since the last pass. Package-visible for tests, which do not wait for the delay.
    package func flush() {
        guard let node = NodeIdentity.nodeID(in: database) else { return }
        let lists = Brief.Kind.allCases.map { RemoteResources.todayDTO(today.brief(BriefRequest(kind: $0))) }
        let changed = lists.filter { logged[$0.kind] != SyncLog.todayContent($0) }
        if changed.isEmpty { return }
        do {
            try database.write { db in
                for list in changed { try SyncLog.logToday(db, list, node: node) }
            }
            for list in changed { logged[list.kind] = SyncLog.todayContent(list) }
        } catch {
            NSLog("ironpet: cannot log Today: \(error.localizedDescription)")
        }
    }
}
