import Foundation

extension SyncLog {
    /// The dashboard fields whose every change replaces the one before. Only these are pruned.
    package static let prunedDashboardFields = ["storage", "view", "viewed_at"]

    /// Deletes the `set` changes of a dashboard field that a newer version has replaced, so `sync_changes` holds one change per field
    /// and not one per version. Without this, a dashboard that writes its storage all day logs every state of it for good.
    ///
    /// A change is kept when
    /// - it is the version in `sync_versions` (the newest of its field), or no newer version of its field exists,
    /// - it is not a `set` (tombstones and appends are never pruned), or
    /// - it is the highest sequence this node holds in its stream, so no vector goes down and no peer asks for the history again.
    ///
    /// A peer that is behind loses nothing it needs: dashboard fields merge last-writer-wins, so it only needs the newest version of each
    /// field, and it asks for what is past its vector. `sync_versions` is not touched. Pass `id` to prune one dashboard, and `limit` to delete at most that many changes. Returns how many
    /// changes it deleted. Call it inside a `Database.write`.
    @discardableResult
    package static func pruneReplacedDashboards(_ db: Database.Connection, id: String? = nil, limit: Int? = nil) throws -> Int {
        let fields = prunedDashboardFields.map { _ in "?" }.joined(separator: ", ")
        var deleted = 0
        // Dashboards are in the `records` stream, so the highest sequence of each node in that stream is the one to keep.
        for (node, highest) in try SyncExchange.vector(db, stream: .records) {
            if let limit, deleted >= limit { break }
            var args: [Database.Value] = [dashboard, node, highest] + prunedDashboardFields
            if let id { args.append(id) }
            args.append(Int64(limit.map { $0 - deleted } ?? -1))
            try db.execute("""
                DELETE FROM sync_changes WHERE rowid IN (
                    SELECT c.rowid FROM sync_changes c
                    WHERE c.record_type = ? AND c.node_id = ? AND c.sequence < ? AND c.op = 'set' AND c.field IN (\(fields))
                    \(id == nil ? "" : "AND c.record_id = ?")
                    AND EXISTS (SELECT 1 FROM sync_versions v WHERE v.record_type = c.record_type
                                AND v.record_id = c.record_id AND v.field = c.field AND v.version > c.version)
                    LIMIT ?)
                """, args)
            deleted += Int(try db.rows("SELECT changes()").first?.first as? Int64 ?? 0)
        }
        return deleted
    }
}

extension SyncLog {
    /// `pruneReplacedDashboards` for the dashboards in `records` only, so applying a peer's batch does not scan the whole log.
    @discardableResult
    package static func pruneReplacedDashboards(_ db: Database.Connection, in records: [SyncMerge.Record]) throws -> Int {
        var deleted = 0
        for record in Set(records.filter { $0.type == dashboard }) { deleted += try pruneReplacedDashboards(db, id: record.id) }
        return deleted
    }
}

extension Database {
    /// Shrinks a database that was written before pruning, once. It calls `prune` until it returns 0, each call in its own short
    /// transaction so other writes run between the calls and none waits for the whole prune. Then it rebuilds the file with `VACUUM`
    /// and turns on incremental auto-vacuum, so the freed pages go back to the file system. A database that already has incremental
    /// auto-vacuum (every one created from now on, and every one this has run on) is left alone, so it does not run on every launch.
    /// A failure is logged and the next launch tries again; the database stays usable, and changes already pruned stay pruned.
    ///
    /// `prune` returns how many changes it deleted. `VACUUM` holds the write queue while it copies the live rows. Use
    /// `compactHistoryInBackground` from the app so the caller never waits for it.
    package func compactHistory(prune: (Connection) throws -> Int) {
        guard path != nil, unavailableReason == nil else { return }
        let mode = (try? read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }) ?? nil
        guard mode != Self.incrementalAutoVacuum else { return }
        do {
            while try write(prune) > 0 {}
            try vacuumIncremental()
            // Folds the rebuilt file into the main file, so the file on disk is the small one.
            checkpoint()
        } catch {
            NSLog("ironpet: could not compact the change log of \(path?.lastPathComponent ?? "the database"): \(error.localizedDescription)")
        }
    }

    /// `compactHistory` on a utility queue.
    package func compactHistoryInBackground(prune: @escaping @Sendable (Connection) throws -> Int) {
        DispatchQueue.global(qos: .utility).async { [self] in compactHistory(prune: prune) }
    }

    package static let incrementalAutoVacuum: Int64 = 2
}
