import Foundation

/// The brief and the recap a paired Mac synced to this phone, for the Today list. They are read from the change log (`SyncLog.today`), so a
/// phone that never synced Today from a Mac has nothing for it, and never shows the lists of another Mac.
/// `node` is read on the caller's thread, so a caller on the main actor may read main-actor state in it.
// Safe: the stored properties are immutable `let`s, and `Database` serialises its own access.
public final class CachedToday: @unchecked Sendable {
    private let database: Database
    private let node: () -> String?

    /// `node` is the node id of the paired Mac, read at each call because a pairing made before node ids were exchanged learns it later.
    public init(database: PhoneCacheDatabase, node: @escaping () -> String?) {
        self.database = database.database
        self.node = node
    }

    /// The list of `kind` (`brief` or `recap`) as the Mac last logged it. Nil without a node id or a sync.
    public func today(kind: String) throws -> RemoteToday? {
        guard let node = node() else { return nil }
        return try database.read { try SyncLog.todayList($0, node: node, kind: kind) }
    }
}
