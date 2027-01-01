import Foundation

/// The alerts a paired Mac synced to this phone, for the Alerts screen. They are read from the change log (`SyncLog.alerts`), so a phone
/// that never synced alerts from a Mac has none for it, and never shows the alerts of another Mac. Dismissing writes a delete into the log
/// at once, which the sync loop sends to the Mac, and the Mac closes the alert when it applies it.
/// `node` is read on the caller's thread, so a caller on the main actor may read main-actor state in it.
// Safe: the stored properties are immutable `let`s, and `Database` serialises its own access.
public final class CachedAlerts: @unchecked Sendable {
    private let database: Database
    private let node: () -> String?

    /// `node` is the node id of the paired Mac, read at each call because a pairing made before node ids were exchanged learns it later.
    public init(database: PhoneCacheDatabase, node: @escaping () -> String?) {
        self.database = database.database
        self.node = node
    }

    /// The alerts of the Mac, the newest first. Empty without a node id or a sync.
    public func list() throws -> [RemoteAlert] {
        guard let node = node() else { return [] }
        return try database.read { try SyncLog.alerts($0, node: node) }
    }

    public func dismiss(_ id: String) throws {
        guard let node = node() else { return }
        try database.write { try SyncLog.dismissAlert($0, id, node: node) }
    }

    public func dismissAll() throws {
        guard let node = node() else { return }
        try database.write { db in
            for alert in try SyncLog.alerts(db, node: node) { try SyncLog.dismissAlert(db, alert.id, node: node) }
        }
    }
}
