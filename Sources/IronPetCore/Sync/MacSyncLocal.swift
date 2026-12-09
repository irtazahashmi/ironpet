import Foundation
import IronPetKit

/// The Mac as the node that runs a sync (`SyncLocal`), for each Mac it paired to: its vector and pages come from `ironpet.db` through
/// `SyncExchange`, as the routes read them, and what the peer sends goes through `SyncLog.apply`, which writes the log and the Mac's
/// tables and drops the `sync_dirty` marks the write made, so a change from a peer is never logged again as this Mac's own.
///
/// A page is checked as a push is (`SyncExchange.check`) before it is applied, so a peer cannot hand this Mac a change of its own node.
// @unchecked Sendable: `Database` serializes every write on its own queue, and nothing else here changes after init.
package final class MacSyncLocal: SyncTrackingLocal, @unchecked Sendable {
    package let database: Database
    /// Runs after an apply that brought new changes, once its write is done, so the stores read their tables again. Called on the
    /// thread of the sync, not the main actor.
    private let applied: @Sendable () -> Void

    package init(database: Database, applied: @escaping @Sendable () -> Void = {}) {
        self.database = database
        self.applied = applied
    }

    package var nodeID: String? { NodeIdentity.nodeID(in: database) }

    package func syncVector(_ stream: SyncStream) throws -> SyncVector { try database.read { try SyncExchange.vector($0, stream: stream) } }

    package func syncPage(since: SyncVector, stream: SyncStream, limit: Int, maxBytes: Int) throws -> SyncPage {
        try database.read { try SyncExchange.page($0, since: since, stream: stream, limit: limit, maxBytes: maxBytes) }
    }

    /// Returns how many of the changes won a field here. A batch this Mac has whole changes nothing and reloads nothing.
    @discardableResult
    package func apply(_ batch: [Change], now: Date) throws -> Int { try applyTracked(batch, now: now).won }

    /// As `apply`, with the records the batch created here and the ones both Macs had, and the duplicates merged after it.
    package func applyTracked(_ batch: [Change], now: Date) throws -> SyncApplied {
        guard !batch.isEmpty else { return SyncApplied() }
        let (applied, new) = try database.write { db -> (SyncApplied, Bool) in
            guard let own = NodeIdentity.nodeID(db) else { return (SyncApplied(), false) }
            // A page is a prefix of each node's changes past this Mac's vector, so it reads as a push from zero. A page is of one
            // stream, the one of its first change; a change of another stream fails the check.
            let stream = batch.first.flatMap { SyncExchange.stream(of: $0.recordType) } ?? .records
            let batch = SyncPush(since: [:], changes: batch, stream: stream)
            try SyncExchange.check(batch, own: own)
            try SyncExchange.checkNodes(batch, have: try SyncExchange.vector(db, stream: stream))
            guard let (outcome, duplicates) = try SyncLog.applyTracked(db, batch.changes, now: now) else { return (SyncApplied(), false) }
            return (SyncApplied(won: outcome.applied.count, created: outcome.created, joined: outcome.joined, merged: duplicates), !outcome.recorded.isEmpty)
        }
        if new { self.applied() }
        return applied
    }

    package func observeCommits(_ observer: @escaping @Sendable () -> Void) { database.observeCommits(observer) }
}
