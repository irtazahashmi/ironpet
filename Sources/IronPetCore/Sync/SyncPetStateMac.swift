import Foundation
import IronPetKit

/// Logs the pet of this Mac (its mood, badge, tricks, accent, background and bubbles) into the change log, so a paired phone draws the
/// Pet screen with the Mac away (`SyncLog.petState`).
///
/// The events that change what the screen draws (the mood, a bubble, the settings, the assets, and the alerts and sessions behind the
/// badge) schedule one pass after `delay`, and a burst makes one write. A pass logs the state only when what the screen draws changed.
/// The log has one record for this Mac, whose fields are replaced and never appended, and nothing deletes it.
@MainActor
package final class PetStateLog {
    private let database: Database
    private weak var api: IronPetAPI?
    private let events: APIEventBus
    private let delay: Duration
    private var subscription: APIEventBus.Subscription?
    private var pending: Task<Void, Never>?
    private var running = false
    private var again = false
    /// What the state looked like when it was logged (`SyncLog.petStateContent`). Nil until the first pass.
    private var logged: String?

    /// The kinds that change the pet's state. A session or an alert changes the badge, and the mood follows it.
    private static let kinds: Set<APIEventKind> = [.petMood, .bubbleShown, .bubbleDismissed, .settingsChanged, .assetsChanged, .alertsChanged, .agentsChanged]

    /// `delay` is shorter than the phone's wait after an event (500 ms), so the phone's sync finds the change logged.
    package init(database: Database, api: IronPetAPI, events: APIEventBus, delay: Duration = .milliseconds(250)) {
        self.database = database
        self.api = api
        self.events = events
        self.delay = delay
    }

    package func start() {
        guard subscription == nil else { return }
        subscription = events.subscribe { [weak self] event in
            guard Self.kinds.contains(event.kind) else { return }
            MainActor.assumeIsolated { self?.schedule() }
        }
        schedule()
    }

    package func stop() {
        subscription?.cancel()
        subscription = nil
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
            await self.flush()
        }
    }

    /// Logs the state if it changed since the last pass. Package-visible for tests, which do not wait for the delay. The asset manifest
    /// is read asynchronously, so a change that arrives meanwhile runs one more pass after this one.
    package func flush() async {
        guard !running else { again = true; return }
        running = true
        defer { running = false }
        repeat {
            again = false
            await logOnce()
        } while again
    }

    private func logOnce() async {
        guard let api, let node = NodeIdentity.nodeID(in: database) else { return }
        let resources = RemoteResources(api: api, device: "sync")
        let dto = await resources.petDTO()
        let state = SyncedPetState(pet: dto.pet, bubbles: resources.bubbleDTOs(), spriteHash: dto.spriteHash, backgroundHash: dto.backgroundHash)
        let content = SyncLog.petStateContent(state)
        guard content != logged else { return }
        do {
            try database.write { db in try SyncLog.logPetState(db, state, node: node) }
            logged = content
        } catch {
            NSLog("ironpet: cannot log the pet state: \(error.localizedDescription)")
        }
    }
}
