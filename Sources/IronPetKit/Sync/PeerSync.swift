import Foundation

/// The device a node syncs with: the Mac, seen from the standalone phone through `IronPetClient`. It answers pages of the changes the
/// asker lacks and takes the changes it lacks (`SyncExchange`).
public protocol SyncPeer: Sendable {
    func syncChanges(since vector: SyncVector, limit: Int?) async throws -> SyncPage
    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult
}

extension IronPetClient: SyncPeer {}

/// The node that runs the sync: the standalone phone (`StandaloneDatabase`). It reads its own log and applies what the peer sends.
public protocol SyncLocal: Sendable {
    /// This node's id. Nil when it has no change log.
    var nodeID: String? { get }
    /// What this node holds of every node's log (`SyncExchange.vector`).
    func syncVector() throws -> SyncVector
    /// A page of this node's log past `since` (`SyncExchange.page`).
    func syncPage(since: SyncVector, limit: Int, maxBytes: Int) throws -> SyncPage
    /// Merges a batch from the peer into the log and the tables. Applying a change twice changes nothing.
    @discardableResult func apply(_ batch: [Change], now: Date) throws -> Int
    /// Calls `observer` after every committed write, on the database's queue.
    func observeCommits(_ observer: @escaping @Sendable () -> Void)
}

extension StandaloneDatabase: SyncLocal {
    public func syncVector() throws -> SyncVector { try database.read { try SyncExchange.vector($0) } }

    public func syncPage(since: SyncVector, limit: Int, maxBytes: Int) throws -> SyncPage {
        try database.read { try SyncExchange.page($0, since: since, limit: limit, maxBytes: maxBytes) }
    }

    public func observeCommits(_ observer: @escaping @Sendable () -> Void) { database.observeCommits(observer) }
}

/// One sync of a node with its peer: pull the changes the node lacks, page by page, and apply each page; then push the node's changes
/// the peer lacks, in batches under the peer's body limit.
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
        /// The highest sequence of this node's own log that the run pushed or found the peer already had.
        public var pushedThrough: Int64 = 0
        /// The peer's node id, as its first page named it. Nil from a peer before sync step 3.
        public var peerNode: String?
    }

    /// Runs one sync. `limit` is the page size to ask for (nil lets the peer choose). `warn` gets a line for each change skipped.
    /// Throws on the first failure; what was applied and pushed until then stays.
    public static func run(local: any SyncLocal, peer: any SyncPeer, limit: Int? = nil, now: @Sendable () -> Date = Date.init,
                           warn: @Sendable (String) -> Void = { NSLog("ironpet: %@", $0) }) async throws -> Report {
        var report = Report()

        // Pull. `since` moves with each page, so a page whose rows did not read back on the peer is not asked for again in this run.
        var since = try local.syncVector()
        var have: SyncVector
        while true {
            let page = try await peer.syncChanges(since: since, limit: limit)
            if report.peerNode == nil, let node = page.node, SyncPeerStore.isValidNodeID(node) { report.peerNode = node }
            if !page.changes.isEmpty {
                report.applied += try local.apply(page.changes, now: now())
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
            let page = try local.syncPage(since: cursor, limit: SyncExchange.maxChanges, maxBytes: SyncExchange.maxPageBytes)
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
                let result = try await peer.pushChanges(SyncPush(since: peerHas, changes: batch))
                report.pushed += result.accepted
                peerHas = result.have
            }
            let before = cursor
            cursor.merge(page.vector, uniquingKeysWith: max)
            guard page.more, cursor != before else { break }
        }
        if let own = local.nodeID { report.pushedThrough = cursor[own] ?? 0 }
        return report
    }
}
