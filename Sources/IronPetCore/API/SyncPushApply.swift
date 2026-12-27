import Foundation
import IronPetKit

/// The write of a peer's push (`SyncAPI.push`). It runs on the database's write queue, never on the main thread, so it holds no
/// main-actor state: what it needs comes in as values.
enum SyncPushApply {
    struct Applied {
        var result: SyncPushResult
        var summary: SyncSummary
    }

    /// Checks the batch against what this Mac has and applies it, inside the transaction `db` is in. `apply` replaces the merge engine
    /// (tests).
    static func run(_ db: Database.Connection, _ push: SyncPush, apply: ((Database.Connection, [Change]) throws -> Int)?) throws -> Applied {
        var summary = SyncSummary()
        let own = try node(db)
        try SyncExchange.check(push, own: own)
        let stream = push.stream ?? .records
        let have = try SyncExchange.vector(db, stream: stream)
        try SyncExchange.checkNodes(push, have: have)
        if let node = SyncExchange.gap(push, have: have) {
            throw APIError.conflict("the batch starts past what this Mac has of \(node); ask for its vector again")
        }
        var accepted = 0
        if !push.changes.isEmpty {
            if let apply {
                accepted = try apply(db, push.changes)
            } else if let tracked = try SyncLog.applyTracked(db, push.changes) {
                accepted = tracked.outcome.recorded.count
                summary = SyncSummary(created: tracked.outcome.created, joined: tracked.outcome.joined)
                summary.merged.agents = tracked.duplicates.agents
                summary.merged.automations = tracked.duplicates.automations
                summary.settle()
            }
        }
        return Applied(result: SyncPushResult(accepted: accepted, have: try SyncExchange.vector(db, stream: stream)), summary: summary)
    }

    /// This node's id, from the change log's clock. `unavailable` when the database has no change log.
    static func node(_ db: Database.Connection) throws -> String {
        guard let node = (try? db.rows("SELECT node_id FROM sync_clock WHERE id = 1"))?.first?.first as? String else {
            throw APIError.unavailable("this Mac has no change log")
        }
        return node
    }
}
