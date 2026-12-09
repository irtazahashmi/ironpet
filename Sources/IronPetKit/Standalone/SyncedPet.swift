import Foundation

/// The pet every device shows (#793): the `pet` record's name and sprite, as the log holds them after the merge. A Mac logs the record when
/// the user changes the pet, and the phone logs it when the user picks one on the phone. The newest change to each field wins on every device.
///
/// The Mac keeps a sprite as a path to a sheet, the phone as the id of one of the six sheets it bundles. `id(forSprite:)` and
/// `sprite(forID:)` convert. A sprite of a custom sheet the phone does not have shows as Ghost, with the synced name.
public struct SyncedPet: Equatable, Sendable {
    /// The six pets the Mac and the phone bundle, in the order of the Mac's lineup.
    public static let builtInIDs = ["ghost", "mochi", "hamster", "panda", "bunny", "cat"]
    public static let ghost = SyncedPet(id: "ghost", name: "Ghost")

    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// The phone's pet id for a Mac's sprite path. No sprite is the bundled Ghost, and so is a sheet the phone does not have.
    public static func id(forSprite sprite: String?) -> String {
        guard let sprite, !sprite.isEmpty else { return "ghost" }
        let stem = ((sprite as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        return builtInIDs.contains(stem) ? stem : "ghost"
    }

    /// The sprite to log for a pet id: none for Ghost, otherwise the sheet's path in the user's pet folder on a Mac.
    public static func sprite(forID id: String) -> String? {
        id == "ghost" || !builtInIDs.contains(id) ? nil : "~/.ironpet/pets/\(id).png"
    }

    /// The record in the log, or nil while no device has logged a pet.
    package static func current(_ db: Database.Connection) -> SyncedPet? {
        let rows = (try? db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ?", [SyncLog.pet, SyncLog.pet])) ?? []
        var name: String?, sprite: String?, logged = false
        for row in rows {
            guard let field = row[0] as? String, let json = row[1] as? String else { continue }
            let value = SyncLog.value(json) as? String
            if field == "name" { name = value; logged = true }
            if field == "sprite" { sprite = value; logged = true }
        }
        guard logged else { return nil }
        let id = id(forSprite: sprite)
        return SyncedPet(id: id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? id.prefix(1).uppercased() + id.dropFirst())
    }
}

extension SyncLog {
    /// Logs the pet's name and sprite as the user's change. Only a field whose value differs from the logged one becomes a change.
    package static func logPet(_ db: Database.Connection, name: String, sprite: String?, now: Date = Date()) throws {
        try log(db, Snapshot(type: pet, id: pet, fields: [("name", name), ("sprite", sprite)]), agent: nil, now: now)
    }
}

extension StandaloneDatabase {
    /// The shared pet as this phone and the devices it synced with last chose it. Nil when no device has chosen one.
    public var pet: SyncedPet? { try? database.read { SyncedPet.current($0) } ?? nil }

    /// The user picked a pet on this phone. Logs it for every device.
    public func setPet(_ pet: SyncedPet, now: Date = Date()) {
        do {
            try database.write { db in
                try SyncLog.logPet(db, name: pet.name, sprite: SyncedPet.sprite(forID: pet.id), now: now)
            }
        } catch {
            NSLog("ironpet: could not log the pet for sync: \(error.localizedDescription)")
        }
    }

    /// Merges the pet this phone stored before the shared pet existed (`standalone.pet`). A pet in the log wins, so on first pairing the
    /// computer's pet replaces the phone's. When a computer has synced and logged none (its pet was never changed), the phone's pet becomes
    /// the shared one. Until a computer has synced, the phone keeps its pet and logs nothing, so a computer paired later still wins.
    /// Returns true when the stored pet is spent and the phone should delete it.
    public func mergeLegacyPet(_ legacy: SyncedPet, computerSynced: Bool) -> Bool {
        if pet != nil { return true }
        guard computerSynced else { return false }
        setPet(legacy)
        return true
    }
}
