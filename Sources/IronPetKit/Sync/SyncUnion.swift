import Foundation

/// Fields of a record that every device's value contributes to, instead of the newest write winning. Two devices that each learned
/// another alias for `person:sam` keep both, and the user's page (`me`) keeps the name a device learned over the built-in one.
///
/// The value is worked out from the log every time a record is applied, so each device reaches the same result from the same changes
/// and applying the same batch again changes nothing. A list is a set of items with an add and a remove per item (`members`): a device
/// that removes an alias logs the removal as an entry, so the removal holds against a device that still lists the alias. A change older
/// than the record's tombstone is ignored, so a page that was deleted and made again does not get its old aliases back.
extension SyncLog {
    /// The built-in name of the user's page, which a name the user's devices learned replaces.
    static let defaultUserName = "About me"
    static let userPage = "me"

    /// Whether a lost write of this field still changes the merged value, so the record must be applied again.
    package static func unions(_ type: String, _ id: String, _ field: String) -> Bool {
        guard type == memoryEntity else { return false }
        return field == "aliases" || field == "identifiers" || field == "aliases_removed" || field == "identifiers_removed" || (id == userPage && field == "name")
    }

    /// The log's own record of a removed alias or identifier: an entry of the page under `<field>_removed`, with the item as its id.
    package static func removalField(_ field: String) -> String { "\(field)_removed" }

    package static func removalEntry(_ page: String, _ field: String, _ key: String) -> String { "\(page)|\(removalField(field))|\(key)" }

    /// The text an item is compared by.
    package static func memberKey(_ item: String) -> String { item.trimmingCharacters(in: .whitespaces).lowercased() }

    /// The items of an `aliases` or `identifiers` list as the log has them, in a fixed order, or nil when the log holds no write of the
    /// field. Every `set` of the field from every node counts as adding its items at its version, and a removal entry
    /// (`<field>_removed`) takes an item out at its version, but a set only adds an item the log has not listed before or one the
    /// same node removed since it last listed it. An item is in the list when its latest add is newer than its latest removal, so a
    /// removal sticks against a device that still lists the item, even when that device edits its list afterwards. The device that
    /// removed an item can add it again.
    package static func members(_ db: Database.Connection, _ type: String, _ id: String, _ field: String) throws -> [String]? {
        let tombstone = (try db.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ''", [type, id])
            .first?.first as? String).flatMap(FieldVersion.init)
        func live(_ version: FieldVersion) -> Bool { tombstone.map { version > $0 } ?? true }
        // Removals first: a set only adds an item it did not merely carry along, and that depends on who removed the item.
        var removedBy: [String: [FieldVersion]] = [:]
        for row in try db.rows("""
            SELECT entry, version FROM sync_changes WHERE record_type = ? AND record_id = ? AND field = ? AND op = 'append'
            """, [type, id, removalField(field)]) {
            guard let entry = row[0] as? String, let version = (row[1] as? String).flatMap(FieldVersion.init), live(version),
                  let key = entry.components(separatedBy: "|\(removalField(field))|").last else { continue }
            removedBy[key, default: []].append(version)
        }
        var added: [String: (version: FieldVersion, text: String)] = [:]
        var order: [String: (version: FieldVersion, position: Int)] = [:]
        var lastSet: [String: [String: FieldVersion]] = [:]   // per node, the version of its latest set that listed the item
        var found = false
        for row in try db.rows("""
            SELECT version, value FROM sync_changes WHERE record_type = ? AND record_id = ? AND field = ? AND op = 'set' ORDER BY version
            """, [type, id, field]) {
            guard let version = (row[0] as? String).flatMap(FieldVersion.init), live(version), let text = row[1] as? String,
                  let list = value(text) as? String else { continue }
            found = true
            let items = list.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for (position, item) in items.enumerated() {
                let key = memberKey(item)
                // A set adds an item the log has not listed before, or one this node removed itself since it last listed it. An item
                // another node removed and this node still lists is carried along by the set, not added again, so a removal holds
                // against a device that edits its list afterwards.
                let own = lastSet[version.node]?[key]
                let fresh = order[key] == nil
                let backAgain = removedBy[key]?.contains { removal in removal.node == version.node && removal < version && (own.map { removal > $0 } ?? true) } ?? false
                if fresh || backAgain { added[key] = (version, item) }
                if fresh { order[key] = (version, position) }
                lastSet[version.node, default: [:]][key] = version
            }
        }
        guard found else { return nil }
        var removed: [String: FieldVersion] = [:]
        for (key, versions) in removedBy { removed[key] = versions.max() }
        return added.filter { entry in removed[entry.key].map { entry.value.version > $0 } ?? true }
            .sorted { (order[$0.key]!.version, order[$0.key]!.position, $0.key) < (order[$1.key]!.version, order[$1.key]!.position, $1.key) }
            .map(\.value.text)
    }

    /// The merged value of a field: `winner` (the stored value, as a column value) for a field that is not combined, the list `members`
    /// works out for `aliases` and `identifiers`, and for the user's page a name a device learned over the built-in one.
    package static func combined(_ db: Database.Connection, _ type: String, _ id: String, _ field: String, winner: Database.Value) throws -> Database.Value {
        guard unions(type, id, field) else { return winner }
        if field != "name" {
            return try members(db, type, id, field).map { $0.joined(separator: "\n") } ?? winner
        }
        guard (winner as? String) == defaultUserName else { return winner }
        let tombstone = (try db.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ''", [type, id])
            .first?.first as? String).flatMap(FieldVersion.init)
        for row in try db.rows("""
            SELECT value, version FROM sync_changes WHERE record_type = ? AND record_id = ? AND field = 'name' AND op = 'set' ORDER BY version DESC
            """, [type, id]) {
            guard let text = row[0] as? String, let name = value(text) as? String, name != defaultUserName, !name.isEmpty,
                  let version = (row[1] as? String).flatMap(FieldVersion.init), tombstone.map({ version > $0 }) ?? true else { continue }
            return name
        }
        return winner
    }
}
