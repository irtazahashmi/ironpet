import Foundation
import IronPetKit

/// The Mac's side of the change log exchange (`SyncExchange`): its vector, pages of the changes a peer lacks, and the changes a peer
/// sends. Attached by the app once `ironpet.db` is open; the remote routes `/v1/sync/*` call it.
@MainActor
package final class SyncAPI {
    package let database: Database
    /// Takes a checked batch of received changes inside the push's write and returns how many were new. Until the merge engine (sync
    /// step 2a) replaces it, it only keeps them in the log (`SyncExchange.keep`) and changes no store.
    package var apply: (Database.Connection, [Change]) throws -> Int = { try SyncExchange.keep($0, $1) }

    package init(database: Database) { self.database = database }

    /// What this Mac has of every node's log.
    package func vector() throws -> SyncVector {
        try call { db in
            _ = try Self.node(db)
            return try SyncExchange.vector(db)
        }
    }

    /// A page of the changes past `since`. `limit` nil is `SyncExchange.defaultLimit`; it is held to 1 to 1000.
    package func changes(since: SyncVector, limit: Int? = nil) throws -> SyncPage {
        try call { db in
            _ = try Self.node(db)
            return try SyncExchange.page(db, since: since, limit: limit ?? SyncExchange.defaultLimit)
        }
    }

    /// Checks and applies a batch a peer sent, in one transaction. A malformed batch is `invalid`; one that starts past what this Mac has
    /// of a node is `conflict`, and nothing of it is kept.
    package func push(_ push: SyncPush) throws -> SyncPushResult {
        do {
            return try database.write { db in
                let own = try Self.node(db)
                try SyncExchange.check(push, own: own)
                let have = try SyncExchange.vector(db)
                try SyncExchange.checkNodes(push, have: have)
                if let node = SyncExchange.gap(push, have: have) {
                    throw APIError.conflict("the batch starts past what this Mac has of \(node); ask for its vector again")
                }
                let accepted = push.changes.isEmpty ? 0 : try apply(db, push.changes)
                return SyncPushResult(accepted: accepted, have: try SyncExchange.vector(db))
            }
        } catch let invalid as SyncExchange.Invalid {
            throw APIError.invalid(invalid.message)
        } catch {
            throw APIError.wrap(error)
        }
    }

    private func call<T>(_ body: (Database.Connection) throws -> T) throws -> T {
        do { return try database.read(body) } catch let invalid as SyncExchange.Invalid {
            throw APIError.invalid(invalid.message)
        } catch {
            throw APIError.wrap(error)
        }
    }

    /// This node's id, from the change log's clock. `unavailable` when the database has no change log.
    private static func node(_ db: Database.Connection) throws -> String {
        guard let node = (try? db.rows("SELECT node_id FROM sync_clock WHERE id = 1"))?.first?.first as? String else {
            throw APIError.unavailable("this Mac has no change log")
        }
        return node
    }
}
