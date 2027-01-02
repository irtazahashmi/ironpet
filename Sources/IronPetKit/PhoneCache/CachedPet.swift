import Foundation

/// The state of the pet a paired Mac synced to this phone, for the Pet screen: mood, badge, tricks, accent, background and bubbles. It is
/// read from the change log (`SyncLog.petState`), so a phone that never synced a pet state from a Mac has nothing for it, and never shows
/// the pet of another Mac.
/// `node` is read on the caller's thread, so a caller on the main actor may read main-actor state in it.
// Safe: the stored properties are immutable `let`s, and `Database` serialises its own access.
public final class CachedPet: @unchecked Sendable {
    private let database: Database
    private let node: () -> String?

    /// `node` is the node id of the paired Mac, read at each call because a pairing made before node ids were exchanged learns it later.
    public init(database: PhoneCacheDatabase, node: @escaping () -> String?) {
        self.database = database.database
        self.node = node
    }

    /// The pet and its bubbles as the Mac last logged them. Nil without a node id or a sync.
    public func state() throws -> SyncedPetState? {
        guard let node = node() else { return nil }
        return try database.read { try SyncLog.petState($0, node: node) }
    }
}
