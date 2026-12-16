import Foundation

/// Keeps the standalone phone and its Mac in step: one `PeerSync` run when it starts (the phone connected or came to the front), one
/// shortly after a change of the phone's own, and one every `interval`. One run at a time; a request during a run runs once more after it.
///
/// A run that fails leaves what it did in the logs, and the next run starts from the vectors again, so the loop keeps no position of
/// its own. While the Mac cannot be reached each timer tick tries again, which is how the loop learns it is back.
///
/// The demo's sample Mac never gets one: it is not a real Mac, so there is nothing to sync with.
@MainActor
public final class SyncLoop {
    /// When the last run finished without an error.
    public private(set) var lastSynced: Date?
    /// Why the last run failed. Nil after a run that worked.
    public private(set) var lastError: String?
    /// Called on the main actor after each run that worked, with what it did.
    public var onSynced: ((PeerSync.Report) -> Void)?
    /// Called on the main actor after each run that failed, with its error. A run cancelled by `stop` calls nothing.
    public var onFailed: ((any Error) -> Void)?
    /// Called on the main actor when a run learns the peer's node id and it differs from the one the loop was made with, as for a Mac
    /// paired before node ids were exchanged. The phone keeps it with the pairing.
    public var onPeerNode: ((String) -> Void)?
    /// Called on the main actor when the peer answered a run with 401: it revoked this device's token, as when the user removed this
    /// device there (decision 6 of sync step 3). The owner forgets the peer too. The loop keeps running until the owner stops it.
    public var onUnauthorized: (() -> Void)?
    /// The meeting audio exchange (sync step 7c). After each run that worked, with a peer that can move audio, a pass fetches and sends
    /// the audio of meetings. It is a task of its own: the records of a run are already in place when it starts, and a slow transfer
    /// never delays the next run.
    public var audio: MeetingAudioSync?

    /// Where the loop records each run's outcome for its peer in `sync_peers`: a success sets the peer's last success, a failure marks
    /// it unreachable since then. A run cancelled by `stop` records nothing.
    public struct Registration: Sendable {
        public var store: SyncPeerStore
        /// The peer's node id when it is known before the first run. A failure with no known node records nothing.
        public var nodeID: String?
        /// The row for the peer under a node id.
        public var record: @Sendable (String) -> SyncPeerRecord
        /// When true, a run records its outcome only while the peer still has a row of the same direction, checked in the same
        /// write, so a run that ends after the user removed the peer does not add it back. The Mac sets it for the Macs it paired to.
        public var existingOnly: Bool

        public init(store: SyncPeerStore, nodeID: String?, existingOnly: Bool = false, record: @escaping @Sendable (String) -> SyncPeerRecord) {
            self.store = store
            self.nodeID = nodeID
            self.existingOnly = existingOnly
            self.record = record
        }

        /// The Mac of a pairing, as an outbound peer.
        public init(store: SyncPeerStore, device: PairedDevice) {
            self.init(store: store, nodeID: device.nodeID) { node in
                var device = device
                device.nodeID = node
                // `peerRecord` is nil only without a node id, and the line above sets one.
                return device.peerRecord ?? SyncPeerRecord(nodeID: node, name: "Mac", kind: .mac, direction: .outbound)
            }
        }

        /// The condition of a record: always true, or with `existingOnly` "the peer still has a row". A run that learned a new node
        /// id for the peer checks the row under the id the loop was made with.
        private func known(_ node: String) -> (Database.Connection) throws -> Bool {
            guard existingOnly else { return { _ in true } }
            let ids = [node, nodeID].compactMap { $0 }
            let direction = record(node).direction.rawValue
            return { db in
                try ids.contains { !(try db.rows("SELECT 1 FROM sync_peers WHERE node_id = ? AND direction = ?", [$0, direction])).isEmpty }
            }
        }

        func save(_ result: Result<PeerSync.Report, any Error>, at: Date) {
            do {
                switch result {
                case .success(let report):
                    guard let node = report.peerNode ?? nodeID else { return }
                    // A peer that never synced before this run: what the run brought is the summary of the pairing (#796).
                    let first = store.peer(nodeID: node)?.lastSuccess == nil
                    try store.recordSuccess(record(node), at: at, if: known(node))
                    if first, !report.summary.isEmpty, store.peer(nodeID: node) != nil {
                        store.openSummary(nodeID: node, at: at)
                        store.addToSummary(report.summary, nodeID: node, at: at)
                    }
                case .failure(let error):
                    guard !(error is CancellationError), let nodeID else { return }
                    try store.recordFailure(record(nodeID), at: at, if: known(nodeID))
                }
            } catch {
                NSLog("ironpet: could not record the sync with peer %@: %@", nodeID ?? "?", error.localizedDescription)
            }
        }
    }

    private let local: any SyncLocal
    private let peer: any SyncPeer
    private let interval: Duration
    private let debounce: Duration
    private let limit: Int?
    private var registration: Registration?
    private var started = false
    private var timer: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var audioRun: Task<Void, Never>?
    /// Counts audio passes, so a pass cancelled by `stop` that ends after a new `start` does not clear the new one.
    private var audioGeneration = 0
    private var again = false
    /// Counts runs, so a run cancelled by `stop` that finishes after a new `start` does not touch the new one.
    private var generation = 0
    /// The highest sequence of the phone's own log the last run pushed. A write that logs past it is a local change to send.
    private var pushedThrough: Int64 = -1

    /// `interval` is the period of the timer, `debounce` the wait after a local change, so a burst of writes goes in one run.
    /// `registration`, when given, records each run for the peer in `sync_peers`.
    public init(local: any SyncLocal, peer: any SyncPeer, interval: Duration = .seconds(60), debounce: Duration = .seconds(2), limit: Int? = nil,
                registration: Registration? = nil) {
        self.local = local
        self.peer = peer
        self.interval = interval
        self.debounce = debounce
        self.limit = limit
        self.registration = registration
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
        audioRun?.cancel()
        audioRun = nil
        audioGeneration += 1
        timer = nil
        pending = nil
        running = nil
        again = false
        generation += 1
    }

    /// As `stop`, and returns once a run on its way has finished, so the loop records nothing for its peer afterwards. Removing a peer
    /// waits for it before it drops the peer's row.
    public func stopAndWait() async {
        let run = running
        stop()
        await run?.value
    }

    /// Runs a sync now, or once more after the one going on. Does nothing while stopped.
    public func syncNow() {
        guard started else { return }
        guard running == nil else {
            again = true
            return
        }
        let local = local, peer: any SyncPeer = CancellablePeer(peer), limit = limit, registration = registration
        generation += 1
        let run = generation
        running = Task { [weak self] in
            // The outcome is recorded off the main actor, in the same task as the run.
            let work = Task.detached { () -> Result<PeerSync.Report, any Error> in
                let result: Result<PeerSync.Report, any Error>
                do { result = .success(try await PeerSync.run(local: local, peer: peer, limit: limit)) } catch { result = .failure(error) }
                if !Task.isCancelled { registration?.save(result, at: Date()) }
                return result
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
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
            if let node = report.peerNode, node != registration?.nodeID {
                registration?.nodeID = node
                onPeerNode?(node)
            }
            onSynced?(report)
            startAudio(peerNode: report.peerNode ?? registration?.nodeID)
        case .failure(let error):
            let message = error.localizedDescription
            if message != lastError { NSLog("ironpet: sync with the Mac failed, trying again later: %@", message) }
            lastError = message
            onFailed?(error)
            if (error as? ClientError) == .unauthorized { onUnauthorized?() }
        }
        if again {
            again = false
            syncNow()
        }
    }

    /// One audio pass, unless one is going on. A pass that fails leaves its part files, and the next run's pass goes on from them.
    private func startAudio(peerNode: String?) {
        guard audioRun == nil, let audio, let peer = peer as? any MeetingAudioPeer else { return }
        audioGeneration += 1
        let token = audioGeneration
        audioRun = Task { [weak self] in
            do { _ = try await audio.run(peer: peer, peerNode: peerNode) } catch is CancellationError {} catch {
                NSLog("ironpet: meeting audio sync failed, trying again later: %@", error.localizedDescription)
            }
            guard let self, self.audioGeneration == token else { return }
            self.audioRun = nil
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

    private func ownSequence() -> Int64 { ((try? local.ownSequence()) ?? nil) ?? 0 }
}

/// Makes a request only while the run that asks is not cancelled. `PeerSync.run` does not check for cancellation between requests, so
/// a run cancelled by `SyncLoop.stop` would otherwise go on sending the requests of its pull and push after `stop` returned.
private struct CancellablePeer: SyncPeer {
    let base: any SyncPeer

    init(_ base: any SyncPeer) { self.base = base }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        try Task.checkCancellation()
        return try await base.syncChanges(since: vector, limit: limit, stream: stream)
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        try Task.checkCancellation()
        return try await base.pushChanges(push)
    }
}
