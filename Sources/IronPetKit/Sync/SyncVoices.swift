import Foundation

/// Keeps a device's named voices (`VoiceStore`) and the change log (`SyncLog`) in step, so every paired device learns the voices of the
/// others. Each voice is a `voice` record under its id. The voice store stays each device's own encrypted file with its own key; the
/// log holds the voiceprint (`centroid`) only sealed under that key (`SyncSeal`), and no file other than the voice store holds it
/// in the clear.
///
/// A change made here (`VoiceStore.observer`) is logged as the user's. A change that arrives by sync is written into the store inside
/// the merge's transaction (`apply`). Concurrent changes to one voice follow the log's rule for every record: each field takes the value
/// with the highest version, so the last rename wins, and a delete is final. Two enrollments of one voice at the same time keep the
/// one with the later centroid, since the centroid is one field.
///
/// Two voices of the same name that were enrolled on different devices have different ids. They are joined into one when they meet
/// (`VoiceStore.applySynced`); the log then holds the survivor's new centroid and the other's delete, as changes of this device.
package final class SyncVoices: @unchecked Sendable {
    package let store: VoiceStore
    /// The database retains this object, so it cannot retain the database.
    private weak var database: Database?

    /// Starts keeping `store` and the log of `database` in step: logs the voices already stored that the log lacks, and stores the ones
    /// the log has that the store lacks, which a quit between the two leaves behind.
    /// `catchUp` false leaves `catchUp()` to the caller, for a store whose key is not loaded yet.
    package init(database: Database, store: VoiceStore, catchUp: Bool = true) {
        self.database = database
        self.store = store
        database.attach(voices: self)
        store.observer = { [weak self] change in self?.record(change) }
        if catchUp { self.catchUp() }
    }

    // MARK: Fields

    static let name = "name", seconds = "seconds", meetings = "meetings", created = "created", updated = "updated", model = "model"

    /// The fields of a voice as the log keeps them. Times are whole milliseconds, so a value reads back as the text it was logged as.
    static func snapshot(_ voice: StoredVoice) -> SyncLog.Snapshot {
        func ms(_ seconds: Double) -> Int64 { Int64((seconds * 1000).rounded()) }
        return SyncLog.Snapshot(type: SyncLog.voice, id: voice.id, fields: [
            (name, voice.name),
            (SyncLog.voiceCentroid, bytes(voice.centroid).base64EncodedString()),
            (seconds, ms(voice.seconds)),
            (meetings, Int64(voice.confirmedMeetings)),
            (created, ms(voice.created.timeIntervalSince1970)),
            (updated, ms(voice.updated.timeIntervalSince1970)),
            (model, voice.modelId),
        ])
    }

    private static func bytes(_ floats: [Float]) -> Data {
        var data = Data(capacity: floats.count * 4)
        for value in floats {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func floats(_ data: Data) -> [Float]? {
        guard !data.isEmpty, data.count % 4 == 0 else { return nil }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 4).map { index in
            let bits = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
            return Float(bitPattern: bits)
        }
    }

    // MARK: Local changes

    private func record(_ change: VoiceStore.Change) {
        guard let database else { return }
        do {
            try database.write { db in
                switch change {
                case .saved(let voices): for voice in voices { try SyncLog.log(db, Self.snapshot(voice), agent: nil) }
                case .removed(let ids):
                    for id in ids { try SyncLog.logDelete(db, SyncLog.voice, id, agent: nil) }
                    try Self.forgetValues(db, ids)
                case .removedAll:
                    let ids = try liveIDs(db)
                    for id in ids { try SyncLog.logDelete(db, SyncLog.voice, id, agent: nil) }
                    try Self.forgetValues(db, ids)
                }
            }
        } catch {
            NSLog("ironpet: could not log a voice change for sync: \(error.localizedDescription)")
        }
    }

    /// Blanks the logged voiceprint of voices that are deleted, as forgetting memory blanks its text: the changes and the tombstone stay
    /// in the log with `null` as the centroid, so forgetting a voice leaves no voiceprint in `ironpet.db`, not even sealed.
    private static func forgetValues(_ db: Database.Connection, _ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let arguments: [Database.Value] = [SyncLog.voice, SyncLog.voiceCentroid] + ids.map { $0 as Database.Value }
        for table in ["sync_changes", "sync_versions"] {
            try db.execute("UPDATE \(table) SET value = 'null' WHERE record_type = ? AND field = ? AND value <> 'null' AND record_id IN (\(marks))",
                           arguments)
        }
    }

    /// The ids of the voices the log holds that are not deleted and belong to this store's embedding model.
    private func liveIDs(_ db: Database.Connection) throws -> [String] {
        let rows = try db.rows("SELECT DISTINCT record_id FROM sync_versions WHERE record_type = ?", [SyncLog.voice])
        return try rows.compactMap { $0[0] as? String }.filter { id in
            let merged = try Self.merged(db, id)
            return !merged.deleted && merged.fields[Self.model].flatMap { SyncLog.value($0) as? String } == store.modelId
        }
    }

    // MARK: Merged changes

    private struct Merged {
        var fields: [String: String] = [:]
        var deleted = false
    }

    private static func merged(_ db: Database.Connection, _ id: String) throws -> Merged {
        var merged = Merged()
        for row in try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ?", [SyncLog.voice, id]) {
            guard let field = row[0] as? String, let value = row[1] as? String else { continue }
            if field.isEmpty { merged.deleted = true } else { merged.fields[field] = value }
        }
        return merged
    }

    /// The voice a record's merged fields describe. Nil while a field is missing, and for a voice of another embedding model, which this
    /// device does not use. Throws when the voiceprint cannot be opened.
    private func voice(_ db: Database.Connection, _ id: String, _ fields: [String: String]) throws -> StoredVoice? {
        func value(_ field: String) -> Database.Value { fields[field].flatMap { SyncLog.value($0) } }
        func int(_ field: String) -> Int64? {
            switch value(field) {
            case let v as Int64: return v
            case let v as Double: return Int64(v)
            default: return nil
            }
        }
        guard let model = value(Self.model) as? String, model == store.modelId,
              let name = (value(Self.name) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              let seconds = int(Self.seconds), let meetings = int(Self.meetings), let created = int(Self.created), let updated = int(Self.updated),
              let sealed = fields[SyncLog.voiceCentroid] else { return nil }
        let opened = try db.opened(SyncLog.voice, SyncLog.voiceCentroid, sealed)
        guard let text = SyncLog.value(opened) as? String, let data = Data(base64Encoded: text), let centroid = Self.floats(data) else { return nil }
        return StoredVoice(id: id, name: name, centroid: centroid, seconds: Double(seconds) / 1000, confirmedMeetings: Int(meetings),
                           created: Date(timeIntervalSince1970: Double(created) / 1000), updated: Date(timeIntervalSince1970: Double(updated) / 1000),
                           modelId: model)
    }

    /// Writes the voices `ids` name into the store from their merged fields in the log, and logs what that changed here: a voice joined
    /// with another of its name is logged as this device's change, and the other is deleted. Call it in the `Database.write` of the merge.
    func apply(_ db: Database.Connection, _ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        var incoming: [StoredVoice] = [], removing: [String] = []
        for id in Set(ids).sorted() {
            let merged = try Self.merged(db, id)
            if merged.deleted { removing.append(id) } else if let voice = try voice(db, id, merged.fields) { incoming.append(voice) }
        }
        guard let outcome = store.applySynced(incoming, removing: removing, connection: db) else { return }
        try Self.forgetValues(db, removing)
        for voice in outcome.merged { try SyncLog.log(db, Self.snapshot(voice), agent: nil) }
        for id in outcome.dropped { try SyncLog.logDelete(db, SyncLog.voice, id, agent: nil) }
        try Self.forgetValues(db, outcome.dropped)
    }

    // MARK: Catching up

    /// Logs the stored voices the log does not have yet, then stores what the log has. Does nothing for a device with no voices.
    package func catchUp() {
        guard needsCatchUp else { return }
        guard let database else { return }
        do {
            try database.write { db in
                for voice in store.voices(connection: db) where try !Self.deleted(db, voice.id) { try SyncLog.log(db, Self.snapshot(voice), agent: nil) }
                let ids = try db.rows("SELECT DISTINCT record_id FROM sync_versions WHERE record_type = ?", [SyncLog.voice]).compactMap { $0[0] as? String }
                try apply(db, ids)
            }
        } catch {
            NSLog("ironpet: could not bring the voices and the change log in step: \(error.localizedDescription)")
        }
    }

    /// False for a device with no voices, where catching up reads no key.
    package var needsCatchUp: Bool {
        guard let database else { return false }
        return store.hasFile || hasLoggedVoices(database)
    }

    private func hasLoggedVoices(_ database: Database) -> Bool {
        ((try? database.read { try $0.rows("SELECT 1 FROM sync_versions WHERE record_type = ? LIMIT 1", [SyncLog.voice]) }) ?? []).isEmpty == false
    }

    private static func deleted(_ db: Database.Connection, _ id: String) throws -> Bool {
        try SyncLog.version(db, SyncLog.voice, id, "") != nil
    }
}
