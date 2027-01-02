import Foundation

/// The coding-agent sessions a paired Mac synced to this phone, for the Agents tab. They are read from the change log (`SyncLog.codingSessions`),
/// so a phone that never synced sessions from a Mac has none for it, and never shows the sessions of another Mac.
/// `node` is read on the caller's thread, so a caller on the main actor may read main-actor state in it.
public final class CachedCodingSessions: @unchecked Sendable {
    private let database: Database
    private let node: () -> String?

    /// `node` is the node id of the paired Mac, read at each call because a pairing made before node ids were exchanged learns it later.
    public init(database: PhoneCacheDatabase, node: @escaping () -> String?) {
        self.database = database.database
        self.node = node
    }

    /// The sessions of the Mac, the most recently updated first. Empty without a node id or a sync.
    public func list() throws -> [RemoteAgent] {
        guard let node = node() else { return [] }
        return try database.read { try SyncLog.codingSessions($0, node: node) }
    }

    public func get(_ id: String) throws -> RemoteAgent? { try list().first { $0.id == id } }
}
