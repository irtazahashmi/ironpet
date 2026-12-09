import Foundation

/// The device a node syncs with: the Mac, seen from the standalone phone through `IronPetClient`. It answers pages of the changes the
/// asker lacks and takes the changes it lacks (`SyncExchange`).
public protocol SyncPeer: Sendable {
    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage
    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult
}

extension IronPetClient: SyncPeer {}

/// The node that runs the sync: the standalone phone (`StandaloneDatabase`). It reads its own log and applies what the peer sends.
public protocol SyncLocal: Sendable {
    /// This node's id. Nil when it has no change log.
    var nodeID: String? { get }
    /// What this node holds of every node's log in `stream` (`SyncExchange.vector`).
    func syncVector(_ stream: SyncStream) throws -> SyncVector
    /// A page of this node's log in `stream` past `since` (`SyncExchange.page`).
    func syncPage(since: SyncVector, stream: SyncStream, limit: Int, maxBytes: Int) throws -> SyncPage
    /// Merges a batch from the peer into the log and the tables. Applying a change twice changes nothing.
    @discardableResult func apply(_ batch: [Change], now: Date) throws -> Int
    /// Calls `observer` after every committed write, on the database's queue.
    func observeCommits(_ observer: @escaping @Sendable () -> Void)
}

/// What one `apply` did, for the pairing summary.
package struct SyncApplied: Sendable {
    package var won = 0
    package var created: [SyncMerge.Record] = []
    package var joined: [SyncMerge.Record] = []
    /// Merges the apply did beyond the shared rules: agents and automations the Mac resolved.
    package var merged = SyncSummary.Merged()

    package init(won: Int = 0, created: [SyncMerge.Record] = [], joined: [SyncMerge.Record] = [], merged: SyncSummary.Merged = .init()) {
        self.won = won
        self.created = created
        self.joined = joined
        self.merged = merged
    }
}

/// A node that says which records an apply created here and which both devices had (the pairing summary, #796). One that does not
/// counts the changes that won and nothing else.
package protocol SyncTrackingLocal: SyncLocal {
    func applyTracked(_ batch: [Change], now: Date) throws -> SyncApplied
}

extension SyncLocal {
    fileprivate func applyTracked(_ batch: [Change], now: Date) throws -> SyncApplied {
        if let tracking = self as? any SyncTrackingLocal { return try tracking.applyTracked(batch, now: now) }
        return SyncApplied(won: try apply(batch, now: now))
    }
}

extension StandaloneDatabase: SyncTrackingLocal {
    public func syncVector(_ stream: SyncStream) throws -> SyncVector { try database.read { try SyncExchange.vector($0, stream: stream) } }

    public func syncPage(since: SyncVector, stream: SyncStream, limit: Int, maxBytes: Int) throws -> SyncPage {
        try database.read { try SyncExchange.page($0, since: since, stream: stream, limit: limit, maxBytes: maxBytes) }
    }

    public func observeCommits(_ observer: @escaping @Sendable () -> Void) { database.observeCommits(observer) }
}

extension SyncLocal {
    /// The vector of the `records` stream.
    public func syncVector() throws -> SyncVector { try syncVector(.records) }

    /// A page of the `records` stream.
    public func syncPage(since: SyncVector, limit: Int, maxBytes: Int) throws -> SyncPage {
        try syncPage(since: since, stream: .records, limit: limit, maxBytes: maxBytes)
    }

    /// The highest sequence of this node's own changes that any stream sends. Nil without a change log.
    func ownSequence() throws -> Int64? {
        guard let node = nodeID else { return nil }
        return try SyncStream.allCases.map { try syncVector($0)[node] ?? 0 }.max() ?? 0
    }
}

/// One sync of a node with its peer, stream by stream (`SyncStream`): pull the changes the node lacks, page by page, and apply each
/// page; then push the node's changes the peer lacks, in batches under the peer's body limit. A peer from before sync step 4 answers
/// the `chats` stream with a page of no stream, and the run leaves chats out with it.
///
/// Nothing is kept between runs but the logs themselves. A run that stops part way, on a network error or a refused push, leaves every
/// page it applied and every batch the peer took in the logs, so the next run starts from the two vectors and neither repeats nor skips a
/// change. A change applied twice would change nothing anyway (`SyncMerge`).
public enum PeerSync {
    /// The remote API's request body limit (the Mac's `RemoteServer.maxBody`).
    public static let maxBodyBytes = 1 << 20
    /// A change whose JSON is larger than this cannot go in a push under `maxBodyBytes`, with the push's vector around it. It stays in
    /// the log and is skipped.
    public static let maxChangeBytes = maxBodyBytes - (16 << 10)

    /// What one run did.
    public struct Report: Equatable, Sendable {
        /// Changes received from the peer and how many of them won a field here.
        public var pulled = 0
        public var applied = 0
        /// Changes the peer took.
        public var pushed = 0
        /// Ids of this node's changes too large to push. They stay in the log.
        public var skipped: [String] = []
        /// The highest sequence of this node's own log that the run pushed, found the peer already had, or could not send to it (the
        /// chats of a peer before sync step 4).
        public var pushedThrough: Int64 = 0
        /// The peer's node id, as its first page named it. Nil from a peer before sync step 3.
        public var peerNode: String?
        /// The peer said on a page that it holds no token for this node that it can read (`SyncPage.peerTokenMissing`).
        public var peerTokenMissing = false
        /// What this run's pulled changes added here and merged, for the summary of a first sync (#796).
        public var summary = SyncSummary()
    }

    /// The records a run created and joined, over all its pages. A record whose changes span two pages is created by the first and
    /// joined by the second, so a joined record the run created itself is not counted as joined.
    private struct Tally {
        var created: [SyncMerge.Record] = []
        var createdSet = Set<SyncMerge.Record>()
        var joined: [SyncMerge.Record] = []
        var merged = SyncSummary.Merged()

        mutating func add(_ applied: SyncApplied) {
            for record in applied.created where createdSet.insert(record).inserted { created.append(record) }
            for record in applied.joined where !createdSet.contains(record) { joined.append(record) }
            merged.agents += applied.merged.agents
            merged.automations += applied.merged.automations
        }

        var summary: SyncSummary {
            var summary = SyncSummary(created: created, joined: Array(Set(joined)))
            summary.merged.agents += merged.agents
            summary.merged.automations += merged.automations
            summary.settle()
            return summary
        }
    }

    /// Runs one sync. `limit` is the page size to ask for (nil lets the peer choose). `warn` gets a line for each change skipped.
    /// Throws on the first failure; what was applied and pushed until then stays.
    public static func run(local: any SyncLocal, peer: any SyncPeer, limit: Int? = nil, now: @Sendable () -> Date = Date.init,
                           warn: @Sendable (String) -> Void = { NSLog("ironpet: %@", $0) }) async throws -> Report {
        var report = Report()
        var tally = Tally()
        // Sequences are shared by the streams: a change logged during the run may sit in a stream already done, below a later change
        // another stream sent. The report claims no more than what was logged when the run started, so the loop runs again for it.
        let start = try local.ownSequence()
        var through: [Int64] = []
        for stream in SyncStream.allCases {
            guard let pushed = try await run(stream, local: local, peer: peer, limit: limit, now: now, warn: warn, report: &report, tally: &tally) else {
                // The peer does not take this stream: nothing of it is left to send.
                if let own = local.nodeID { through.append(try local.syncVector(stream)[own] ?? 0) }
                continue
            }
            through.append(pushed)
        }
        report.pushedThrough = min(through.max() ?? 0, start ?? 0)
        report.summary = tally.summary
        return report
    }

    /// One stream of a run. Returns the highest sequence of this node's own log the push reached, or nil when the peer answered the
    /// pull without the stream: a peer before sync step 4, asked for `chats`.
    private static func run(_ stream: SyncStream, local: any SyncLocal, peer: any SyncPeer, limit: Int?, now: @Sendable () -> Date,
                            warn: @Sendable (String) -> Void, report: inout Report, tally: inout Tally) async throws -> Int64? {
        // Pull. `since` moves with each page, so a page whose rows did not read back on the peer is not asked for again in this run.
        var since = try local.syncVector(stream)
        var have: SyncVector
        while true {
            let page = try await peer.syncChanges(since: since, limit: limit, stream: stream)
            if stream != .records, page.stream != stream { return nil }
            if report.peerNode == nil, let node = page.node, SyncPeerStore.isValidNodeID(node) { report.peerNode = node }
            if page.peerTokenMissing == true { report.peerTokenMissing = true }
            if !page.changes.isEmpty {
                let applied = try local.applyTracked(page.changes, now: now())
                tally.add(applied)
                report.applied += applied.won
                report.pulled += page.changes.count
            }
            let before = since
            since.merge(page.vector, uniquingKeysWith: max)
            have = page.have
            // A page always moves the vector; one that does not would be asked for again forever.
            guard page.more, since != before else { break }
        }

        // Push. `cursor` walks this node's log; `since` stays what the peer last said it has, so a batch after a skipped change still
        // follows on from the peer's log (`SyncExchange.gap`).
        var cursor = have, peerHas = have
        while true {
            let page = try local.syncPage(since: cursor, stream: stream, limit: SyncExchange.maxChanges, maxBytes: SyncExchange.maxPageBytes)
            let encoder = WireJSON.makeEncoder()
            var batch: [Change] = []
            for change in page.changes {
                let size = (try? encoder.encode(change).count) ?? change.value.utf8.count
                if size > maxChangeBytes {
                    report.skipped.append(change.id)
                    warn("sync skipped \(change.id) (\(change.recordType) \(change.recordID)): \(size) bytes is over the \(maxChangeBytes) a push can carry; it stays in the log")
                } else {
                    batch.append(change)
                }
            }
            if !batch.isEmpty {
                // A `records` push names no stream, so a peer before sync step 4 reads it as it always did.
                let result = try await peer.pushChanges(SyncPush(since: peerHas, changes: batch, stream: stream == .records ? nil : stream))
                report.pushed += result.accepted
                peerHas = result.have
            }
            let before = cursor
            cursor.merge(page.vector, uniquingKeysWith: max)
            guard page.more, cursor != before else { break }
        }
        return local.nodeID.map { cursor[$0] ?? 0 } ?? 0
    }
}
