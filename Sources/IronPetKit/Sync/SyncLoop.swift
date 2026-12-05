import Foundation

/// Keeps the standalone phone and its Mac in step: one `PeerSync` run when it starts (the phone connected or came to the front), one
/// shortly after a change of the phone's own, and one every `interval`. One run at a time; a request during a run runs once more after it.
///
/// A run that fails leaves what it did in the logs, and the next run starts from the vectors again, so the loop keeps no position of
/// its own. While the Mac cannot be reached each timer tick tries again, which is how the loop learns it is back.
///
/// The phone in remote mode never makes one: it keeps no data, so it has nothing to sync.
@MainActor
public final class SyncLoop {
    /// When the last run finished without an error.
    public private(set) var lastSynced: Date?
    /// Why the last run failed. Nil after a run that worked.
    public private(set) var lastError: String?
    /// Called on the main actor after each run that worked, with what it did.
    public var onSynced: ((PeerSync.Report) -> Void)?

    private let local: any SyncLocal
    private let peer: any SyncPeer
    private let interval: Duration
    private let debounce: Duration
    private let limit: Int?
    private var started = false
    private var timer: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var again = false
    /// Counts runs, so a run cancelled by `stop` that finishes after a new `start` does not touch the new one.
    private var generation = 0
    /// The highest sequence of the phone's own log the last run pushed. A write that logs past it is a local change to send.
    private var pushedThrough: Int64 = -1

    /// `interval` is the period of the timer, `debounce` the wait after a local change, so a burst of writes goes in one run.
    public init(local: any SyncLocal, peer: any SyncPeer, interval: Duration = .seconds(60), debounce: Duration = .seconds(2), limit: Int? = nil) {
        self.local = local
        self.peer = peer
        self.interval = interval
        self.debounce = debounce
        self.limit = limit
        local.observeCommits { [weak self] in
            Task { @MainActor in self?.committed() }
        }
    }

    /// Whether a run is going on now.
    public var isSyncing: Bool { running != nil }

    /// Syncs now and then every `interval`, until `stop`. Called again while started, it only syncs now, unless a run is going on
    /// (at launch `onAppear` and the scene becoming active both call it).
    public func start() {
        guard !started else {
            if !isSyncing { syncNow() }
            return
        }
        started = true
        // The first run sends everything logged until now, so a write it applies is not taken for a change still to send.
        pushedThrough = ownSequence()
        syncNow()
        let interval = interval
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.syncNow()
            }
        }
    }

    /// Stops the timer and cancels a run on its way. What the run applied or pushed stays.
    public func stop() {
        started = false
        timer?.cancel()
        pending?.cancel()
        running?.cancel()
        timer = nil
        pending = nil
        running = nil
        again = false
        generation += 1
    }

    /// Runs a sync now, or once more after the one going on. Does nothing while stopped.
    public func syncNow() {
        guard started else { return }
        guard running == nil else {
            again = true
            return
        }
        let local = local, peer = peer, limit = limit
        generation += 1
        let run = generation
        running = Task { [weak self] in
            let work = Task.detached { try await PeerSync.run(local: local, peer: peer, limit: limit) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            self?.finish(result, run: run)
        }
    }

    private func finish(_ result: Result<PeerSync.Report, any Error>, run: Int) {
        guard run == generation else { return }
        running = nil
        guard started else { return }
        switch result {
        case .success(let report):
            lastSynced = Date()
            lastError = nil
            pushedThrough = report.pushedThrough
            onSynced?(report)
        case .failure(let error):
            let message = error.localizedDescription
            if message != lastError { NSLog("ironpet: sync with the Mac failed, trying again later: %@", message) }
            lastError = message
        }
        if again {
            again = false
            syncNow()
        }
    }

    /// A write committed on the phone. When it logged a change of the phone's own past what was pushed, a run follows after `debounce`.
    /// Writes the sync itself makes log nothing of the phone's, so they start no run.
    private func committed() {
        guard started else { return }
        pending?.cancel()
        let debounce = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            pending = nil
            if ownSequence() > pushedThrough { syncNow() }
        }
    }

    private func ownSequence() -> Int64 {
        guard let node = local.nodeID else { return 0 }
        return ((try? local.syncVector()) ?? [:])[node] ?? 0
    }
}
