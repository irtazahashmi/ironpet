import Foundation
import IronPetKit

/// The Mac's side of the change log exchange (`SyncExchange`): its vector, pages of the changes a peer lacks, and the changes a peer
/// sends. Attached by the app once `ironpet.db` is open; the remote routes `/v1/sync/*` call it.
@MainActor
package final class SyncAPI {
    package let database: Database
    /// Takes a checked batch of received changes inside the push's write and returns how many were new: the merge engine writes them to
    /// the log and the Mac's tables (`SyncLog.applyTracked`), unless a test sets this to something else.
    package var apply: ((Database.Connection, [Change]) throws -> Int)?
    /// Runs after a push that brought new changes, once its write is done, so the stores read their tables again. Set by `IronPetAPI`.
    package var applied: (() -> Void)?

    package init(database: Database) { self.database = database }

    /// What this Mac has of every node's log in `stream`.
    package func vector(_ stream: SyncStream = .records) throws -> SyncVector {
        try call { db in
            _ = try Self.node(db)
            return try SyncExchange.vector(db, stream: stream)
        }
    }

    /// A page of the changes of `stream` past `since`. `limit` nil is `SyncExchange.defaultLimit`; it is held to 1 to 1000.
    package func changes(since: SyncVector, limit: Int? = nil, stream: SyncStream = .records) throws -> SyncPage {
        try call { db in
            let node = try Self.node(db)
            var page = try SyncExchange.page(db, since: since, stream: stream, limit: limit ?? SyncExchange.defaultLimit)
            page.node = node
            return page
        }
    }

    /// Checks and applies a batch a peer sent, in one transaction on the write queue, so the main thread does not wait for it. A malformed
    /// batch is `invalid`; one that starts past what this Mac has of a node is `conflict`, and nothing of it is kept.
    /// `node` is the device that sent it, when known: what the push brought joins that device's summary while it is open.
    /// Two pushes that arrive together apply in the order they arrived: this call queues its write before it first suspends, and the
    /// queue is serial.
    package func push(_ push: SyncPush, from node: String? = nil) async throws -> SyncPushResult {
        let apply = apply
        let database = database
        do {
            let done = try await database.writeInBackground { db in try SyncPushApply.run(db, push, apply: apply) }
            if let node, !done.summary.isEmpty {
                let summary = done.summary
                try? await database.writeInBackground { db in try SyncPeerStore.addToSummary(db, summary, nodeID: node, at: Date()) }
            }
            if done.result.accepted > 0 { applied?() }
            return done.result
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
    private static func node(_ db: Database.Connection) throws -> String { try SyncPushApply.node(db) }
}
