import Foundation
import IronPetKit

/// Logs the coding-agent sessions this Mac lists (`SessionStore.ordered`: every session that is not idle) into the change log, so a paired
/// phone shows them with the Mac away (`SyncLog.codingSession`).
///
/// The store changes on every hook event, and a running session has many. A change schedules one pass after `delay`, and a burst makes
/// one write. A pass logs a session only when something the Agents tab draws changed, never for its time alone, and logs a delete for
/// each session that left the list. A deleted session keeps only its tombstone (`SyncLog.pruneEndedCodingSessions`), and the log holds
/// at most `SyncLog.maxCodingSessions` live sessions, so the log grows with the sessions of the moment and not with the history.
@MainActor
package final class CodingSessionLog {
    private let database: Database
    private let store: SessionStore
    private let delay: Duration
    private var token: ChangeToken?
    private var pending: Task<Void, Never>?
    /// What each logged session looked like when it was logged, without its time (`SyncLog.codingSessionContent`). Empty until the first
    /// pass, which also deletes the sessions of an earlier run that are not in the list now.
    private var logged: [String: String] = [:]
    private var settled = false

    /// `delay` is shorter than the phone's wait after an `agents.changed` event (500 ms), so the phone's sync finds the change logged.
    package init(database: Database, store: SessionStore, delay: Duration = .milliseconds(250)) {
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

    /// Logs what changed since the last pass. The write is a few rows on the main actor, as the other stores' writes are. Public to the package for tests, which do not wait for the delay.
    package func flush() {
        guard let node = NodeIdentity.nodeID(in: database) else { return }
        let sessions = store.ordered.prefix(SyncLog.maxCodingSessions).map { RemoteResources.dto($0, detail: false) }
        let current = Set(sessions.map(\.id))
        let changed = sessions.filter { logged[$0.id] != SyncLog.codingSessionContent($0) }
        let ended = Set(logged.keys).subtracting(current)
        if settled, changed.isEmpty, ended.isEmpty { return }
        do {
            let contents = try database.write { db -> [String: String] in
                var contents: [String: String] = [:]
                for session in changed {
                    try SyncLog.logCodingSession(db, session, node: node)
                    contents[session.id] = SyncLog.codingSessionContent(session)
                }
                // The first pass finds the sessions an earlier run logged, which this run does not know of.
                let gone = settled ? ended : Set(try SyncLog.loggedCodingSessions(db, node: node)).subtracting(current)
                for id in gone { try SyncLog.logDelete(db, SyncLog.codingSession, SyncLog.codingSessionID(node: node, session: id), agent: nil) }
                if !gone.isEmpty { try SyncLog.pruneEndedCodingSessions(db) }
                return contents
            }
            for (id, content) in contents { logged[id] = content }
            logged = logged.filter { current.contains($0.key) }
            settled = true
        } catch {
            NSLog("ironpet: cannot log the coding sessions: \(error.localizedDescription)")
        }
    }
}
