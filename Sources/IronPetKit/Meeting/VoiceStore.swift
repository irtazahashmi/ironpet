#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// One person ironpet can recognise by voice. Biometric data: it stays in the encrypted store on this Mac or phone.
package struct StoredVoice: Codable, Equatable, Identifiable {
    package init(
        id: String,
        name: String,
        centroid: [Float],
        seconds: Double,
        confirmedMeetings: Int,
        created: Date,
        updated: Date,
        modelId: String
    ) {
        self.id = id
        self.name = name
        self.centroid = centroid
        self.seconds = seconds
        self.confirmedMeetings = confirmedMeetings
        self.created = created
        self.updated = updated
        self.modelId = modelId
    }

    package var id: String
    package var name: String
    /// Unit length, 256 floats.
    package var centroid: [Float]
    package var seconds: Double
    package var confirmedMeetings: Int
    package var created: Date
    package var updated: Date
    package var modelId: String
}

/// The voices ironpet has been taught, in `ironpet.db` (`known_voices` table) or, when given a file URL, in an encrypted file.
/// Each voiceprint centroid is AES-GCM encrypted with a key in the Keychain, so it is useless when copied off the Mac, and holds no
/// audio and no transcript text.
package final class VoiceStore {
    /// The embedding model the centroids belong to. A different id makes every stored centroid meaningless.
    package static let currentModelId = "fluidaudio-offline-wespeaker-256-v1"

    package static let migrations: [Database.Migration] = [
        .init(653, "voices: known speaker metadata with AES-GCM encrypted centroids", sql: """
            CREATE TABLE IF NOT EXISTS known_voices (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                centroid_sealed TEXT NOT NULL,
                seconds REAL NOT NULL,
                confirmed_meetings INTEGER NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                model_id TEXT NOT NULL
            );
            """),
    ]

    package static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let folder = base.appendingPathComponent(ProcessInfo.processInfo.environment["IRONPET_ROOT"] != nil ? "IronPet-test" : "IronPet", isDirectory: true)
        return folder.appendingPathComponent("voices.enc")
    }()

    /// A store whose key never loads, for owners `AppDelegate` has not wired yet and for tests that do not teach voices.
    package static var unwired: VoiceStore { VoiceStore(url: defaultURL, key: { nil }) }

    private let url: URL?
    private var database: Database?
    private let key: () -> SymmetricKey?
    private let lock = NSLock()
    package let modelId: String

    /// What a call changed, for the change log (`SyncVoices`).
    package enum Change: Sendable {
        /// These voices were added or changed.
        case saved([StoredVoice])
        case removed([String])
        /// Every voice was forgotten, also the ones the file cannot show.
        case removedAll
    }

    /// Called after a change made here, outside the store's lock. Not called for a change `applySynced` makes. Set once at launch.
    package var observer: (@Sendable (Change) -> Void)?

    /// Whether the key is in memory. `AppDelegate` points it at `VoiceKeyProvider.isLoaded`; a store with its own key closure is always ready.
    package var keyReady: @Sendable () -> Bool = { true }

    /// True when a voice file exists and its key is not loaded: a Keychain dialog is pending or was denied. Settings shows voices as
    /// locked then, and nothing else in the app waits.
    package var isLocked: Bool { hasFile && !keyReady() }

    /// The key that encrypts the file, which also seals voiceprints in the change log. Nil when the key does not load.
    package func sealingKey() -> SymmetricKey? { key() }

    /// The provider that holds the key in memory, when the owner has one. "Enter voice key" installs a key through it when this computer
    /// has none.
    package var keyProvider: VoiceKeyProvider?

    /// True when voices exist and this computer has no key at all, which is the state of a server that took over from another computer's
    /// data. Every voice is then unreadable, and the server does not create a key of its own.
    package var keyMissing: Bool { keyProvider?.isMissing ?? false }

    package init(url: URL, key: @escaping () -> SymmetricKey?, modelId: String = VoiceStore.currentModelId) {
        self.url = url
        self.database = nil
        self.key = key
        self.modelId = modelId
    }

    package init(database: Database, key: @escaping () -> SymmetricKey?, modelId: String = VoiceStore.currentModelId) {
        self.url = nil
        self.database = database
        self.key = key
        self.modelId = modelId
    }

    /// Switches a pre-launch store to `ironpet.db` once the database opens.
    package func attach(database: Database) {
        lock.lock()
        self.database = database
        lock.unlock()
    }

    /// What the table holds: the voices this key opens, and the rows it does not open, kept as they are so no write ever drops them.
    private struct Snapshot {
        var voices: [StoredVoice] = []
        var opaque: [[Database.Value]] = []

        var opaqueIDs: Set<String> { Set(opaque.compactMap { $0[0] as? String }) }
    }

    /// How many voices of the current embedding model this computer cannot read: sealed under a key it does not have. Voices of another
    /// model are not counted, they are left alone on purpose. Zero while the key is only locked, which `isLocked` reports.
    package var unreadableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let database else { return 0 }
        let model = modelId
        if keyMissing {
            let rows = (try? database.read { try $0.rows("SELECT model_id FROM known_voices") }) ?? []
            return rows.filter { ($0.first as? String) == model }.count
        }
        guard key() != nil, let snapshot = snapshot() else { return 0 }
        return snapshot.opaque.filter { ($0[7] as? String) == model }.count
    }

    /// Voices from the current embedding model. Voices of another model are ignored and kept as they are.
    /// Pass `connection` when already inside `database.read` / `database.write` so the call does not re-enter `database.queue`.
    package func voices(connection: Database.Connection? = nil) -> [StoredVoice] {
        lock.lock()
        defer { lock.unlock() }
        return (read(connection: connection) ?? []).filter { $0.modelId == modelId }
    }

    /// True when stored voices exist (in the database or legacy file), readable or not. Settings uses it to keep "Forget all voices"
    /// available when the Keychain key is locked.
    package var hasFile: Bool {
        lock.lock()
        let db = database
        let file = url
        lock.unlock()
        if let db {
            let hasRows = (try? db.read { conn -> Bool in
                let rows = try conn.rows("SELECT 1 FROM known_voices LIMIT 1")
                return !rows.isEmpty
            }) ?? false
            if hasRows { return true }
        }
        return file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    package var candidates: [VoiceCandidate] {
        voices().map { VoiceCandidate(id: $0.id, name: $0.name, centroid: $0.centroid) }
    }

    /// Adds `embedding` to the person called `name`, or creates them. Clusters with less than the minimum speech do nothing.
    /// `meetingConfirmed` counts the meeting once for this person. Returns the voice, or nil when nothing was stored.
    @discardableResult
    package func enroll(name: String, embedding: [Float], seconds: Double, meetingConfirmed: Bool = true, now: Date = Date()) -> StoredVoice? {
        guard let (voice, written) = enrolled(name: name, embedding: embedding, seconds: seconds, meetingConfirmed: meetingConfirmed, now: now) else {
            return nil
        }
        if written { observer?(.saved([voice])) }
        return voice
    }

    private func enrolled(name: String, embedding: [Float], seconds: Double, meetingConfirmed: Bool, now: Date) -> (StoredVoice, written: Bool)? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, seconds >= SpeakerThresholds.minEnrollSeconds, !embedding.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let stored = read() else {
            NSLog("ironpet: the voice store cannot be read, so it is left as it is. Forget all voices to start again.")
            return nil
        }
        var all = stored.filter { $0.modelId == modelId }
        let unit = SpeakerMatcher.normalized(embedding)
        var voice: StoredVoice
        if let index = all.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            voice = all[index]
            voice.centroid = SpeakerMatcher.merge(voice.centroid, oldSeconds: voice.seconds, unit, newSeconds: seconds)
            voice.seconds += seconds
            if meetingConfirmed { voice.confirmedMeetings += 1 }
            voice.updated = now
            all[index] = voice
        } else {
            voice = StoredVoice(id: UUID().uuidString, name: name, centroid: unit, seconds: seconds,
                                confirmedMeetings: meetingConfirmed ? 1 : 0, created: now, updated: now, modelId: modelId)
            all.append(voice)
        }
        return (voice, write(all))
    }

    package func forget(id: String) {
        guard forgotten(id: id) else { return }
        observer?(.removed([id]))
    }

    private func forgotten(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = read() else {
            NSLog("ironpet: the voice store cannot be read, so no voice was forgotten. Forget all voices deletes the file.")
            return false
        }
        return write(stored.filter { $0.id != id && $0.modelId == modelId })
    }

    /// Why `rename` changed nothing.
    package enum RenameError: Error, Equatable {
        case emptyName
        case nameTaken
        case notFound
        /// The file cannot be read or written, so it is left as it is.
        case unavailable
    }

    /// Gives the voice a new name. Only the name changes: the centroid, speech seconds and meeting count stay, and the
    /// store is sealed again with the same key. Returns the name the voice had.
    @discardableResult
    package func rename(id: String, to newName: String) throws -> String {
        let (old, voice) = try renamed(id: id, to: newName)
        observer?(.saved([voice]))
        return old
    }

    private func renamed(id: String, to newName: String) throws -> (old: String, voice: StoredVoice) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RenameError.emptyName }
        lock.lock()
        defer { lock.unlock() }
        guard let stored = read() else { throw RenameError.unavailable }
        var all = stored.filter { $0.modelId == modelId }
        guard let index = all.firstIndex(where: { $0.id == id }) else { throw RenameError.notFound }
        // `enroll` matches names without regard to case, so a case-only difference from another voice is a clash too.
        guard !all.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { throw RenameError.nameTaken }
        let old = all[index].name
        all[index].name = name
        guard write(all) else { throw RenameError.unavailable }
        return (old, all[index])
    }

    /// Deletes all stored voices (and any legacy file), so nothing is left to recover.
    package func forgetAll() {
        lock.lock()
        if let database {
            try? database.write { try $0.execute("DELETE FROM known_voices") }
        }
        if let url { try? FileManager.default.removeItem(at: url) }
        lock.unlock()
        observer?(.removedAll)
    }

    // MARK: The key

    /// What entering a voice key did.
    package enum EnterKeyResult: Equatable {
        /// The text is not a voice key.
        case notAKey
        /// The key is the one this computer uses already.
        case sameKey
        /// The key opens nothing here, so nothing changed.
        case wrongKey
        /// This computer had no key. The entered key is now its key, and `voices` voices open.
        case installed(voices: Int)
        /// The entered key opened `voices` voices and `terms` word list terms. They are sealed under this computer's key now, and the voices
        /// taught since keep working.
        case opened(voices: Int, terms: Int)
        /// The key could not be stored or the voices could not be written.
        case unavailable
    }

    /// The key as text to copy to another computer: base64 of its 32 bytes. Nil while the key is not loaded.
    package func exportKey() -> String? {
        key().map { $0.withUnsafeBytes { Data($0).base64EncodedString() } }
    }

    private static func parseKey(_ text: String) -> SymmetricKey? {
        let cleaned = text.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: cleaned), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    /// Takes the key of the computer the voices came from, as `exportKey` wrote it there.
    ///
    /// With no key here the entered key becomes this computer's key, when it opens the voices. With a key here (one made after the data
    /// arrived, which taught new voices), the old key only opens the old rows: each is sealed again under this computer's key, the word
    /// list terms of the change log too, and the voices taught since stay as they are. A voice with the name of a newer one joins it.
    package func enterKey(_ text: String) -> EnterKeyResult {
        guard let old = Self.parseKey(text) else { return .notAKey }
        if keyMissing, let keyProvider {
            guard opens(old) else { return .wrongKey }
            guard keyProvider.install(old) else { return .unavailable }
            return .installed(voices: voices().count)
        }
        guard let current = key() else { return .unavailable }
        if old.withUnsafeBytes({ Data($0) }) == current.withUnsafeBytes({ Data($0) }) { return .sameKey }
        return adopt(oldKey: old, currentKey: current)
    }

    /// Whether `key` opens at least one row of the current model, or there is no row to open.
    private func opens(_ key: SymmetricKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let database else { return false }
        let model = modelId
        let rows = (try? database.read { try $0.rows("SELECT \(Self.columns) FROM known_voices") }) ?? []
        return rows.contains { ($0[7] as? String) == model && Self.decode($0, key: key) != nil }
    }

    private func adopt(oldKey: SymmetricKey, currentKey: SymmetricKey) -> EnterKeyResult {
        lock.lock()
        guard let database, let snapshot = snapshot() else { lock.unlock(); return .unavailable }
        let model = modelId
        let opened = snapshot.opaque.compactMap { row -> StoredVoice? in
            guard (row[7] as? String) == model else { return nil }
            return Self.decode(row, key: oldKey)
        }
        var terms = 0
        do {
            terms = try database.write { try SyncSeal.rekey($0, from: oldKey, to: currentKey) }
        } catch {
            NSLog("ironpet: could not seal the change log again under this computer's key: \(error)")
            lock.unlock()
            return .unavailable
        }
        var changed: [StoredVoice] = []
        var dropped: [String] = []
        if !opened.isEmpty {
            var all = snapshot.voices.filter { $0.modelId == model }
            for voice in opened where !all.contains(where: { $0.id == voice.id }) {
                if let index = all.firstIndex(where: { $0.name.caseInsensitiveCompare(voice.name) == .orderedSame }) {
                    var keep = all[index]
                    keep.centroid = SpeakerMatcher.merge(keep.centroid, oldSeconds: keep.seconds, voice.centroid, newSeconds: voice.seconds)
                    keep.seconds += voice.seconds
                    keep.confirmedMeetings += voice.confirmedMeetings
                    keep.created = min(keep.created, voice.created)
                    keep.updated = max(keep.updated, voice.updated)
                    all[index] = keep
                    changed.append(keep)
                    dropped.append(voice.id)
                } else {
                    all.append(voice)
                    changed.append(voice)
                }
            }
            guard write(all) else { lock.unlock(); return .unavailable }
            // A joined voice leaves its old row behind, which the key here cannot open. It goes with the join.
            if !dropped.isEmpty {
                try? database.write { db in for id in dropped { try db.execute("DELETE FROM known_voices WHERE id = ?", [id]) } }
            }
        }
        lock.unlock()
        if opened.isEmpty && terms == 0 { return .wrongKey }
        if !changed.isEmpty { observer?(.saved(changed)) }
        if !dropped.isEmpty { observer?(.removed(dropped)) }
        return .opened(voices: opened.count, terms: terms)
    }

    // MARK: Sync

    /// What `applySynced` did besides storing the voices it was given.
    package struct SyncOutcome: Equatable {
        /// Voices that were joined with another of the same name: the one that stays, with the centroid of both.
        package var merged: [StoredVoice] = []
        /// The ids of the voices that were joined into another and no longer exist here.
        package var dropped: [String] = []
    }

    /// Takes the voices the change log holds: each one replaces the voice with its id, and each id in `removing` is forgotten. A voice of
    /// another embedding model is not stored. Two voices with the same name, one from each device, become one: the one with the lower
    /// id stays, with the centroids weighted by speech seconds (`SpeakerMatcher.merge`), the seconds and meetings added, the earlier
    /// `created` and the later `updated`. Every device picks the same one, so they agree without talking. Nil when the file cannot be
    /// read or written, which leaves it as it is. Pass `connection` when already inside `database.write` so the call does not re-enter `database.queue`.
    package func applySynced(_ incoming: [StoredVoice], removing: [String], connection: Database.Connection? = nil) -> SyncOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = read(connection: connection) else {
            NSLog("ironpet: the voice store cannot be read, so voices from your other devices are not stored yet.")
            return nil
        }
        var all = stored.filter { $0.modelId == modelId && !removing.contains($0.id) }
        var outcome = SyncOutcome()
        for voice in incoming where voice.modelId == modelId {
            if let index = all.firstIndex(where: { $0.id == voice.id }) { all[index] = voice } else { all.append(voice) }
        }
        let names = Dictionary(grouping: all, by: { $0.name.lowercased() })
        for group in names.values where group.count > 1 {
            let ordered = group.sorted { $0.id < $1.id }
            var keep = ordered[0]
            for other in ordered.dropFirst() {
                keep.centroid = SpeakerMatcher.merge(keep.centroid, oldSeconds: keep.seconds, other.centroid, newSeconds: other.seconds)
                keep.seconds += other.seconds
                keep.confirmedMeetings += other.confirmedMeetings
                keep.created = min(keep.created, other.created)
                keep.updated = max(keep.updated, other.updated)
                outcome.dropped.append(other.id)
            }
            all.removeAll { voice in group.contains { $0.id == voice.id } }
            all.append(keep)
            outcome.merged.append(keep)
        }
        guard all == stored.filter({ $0.modelId == modelId }) || write(all, connection: connection) else { return nil }
        return outcome
    }

    // MARK: Storage

    /// Reads a legacy `voices.enc` file with `key`, for one-time migration into `known_voices`.
    package static func readLegacyFile(at url: URL, key: SymmetricKey) -> [StoredVoice]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return try? JSONDecoder.iso.decode([StoredVoice].self, from: plain)
    }

    /// Imports `voices` into the store (merging by id, keeping existing rows). Used by one-time migration.
    package func importVoices(_ incoming: [StoredVoice]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var current = read() else { return false }
        for voice in incoming where !current.contains(where: { $0.id == voice.id }) {
            current.append(voice)
        }
        return write(current)
    }

    /// Nil when stored voices exist but cannot be decrypted or decoded, so a caller never overwrites them with a shorter list.
    private func read(connection: Database.Connection? = nil) -> [StoredVoice]? {
        if let database {
            if let connection { return readConnection(connection) }
            return readDatabase(database)
        }
        guard let url else { return [] }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let key = key() else { return nil }
        return Self.readLegacyFile(at: url, key: key)
    }

    private static let columns = "id, name, centroid_sealed, seconds, confirmed_meetings, created_at, updated_at, model_id"

    /// The voices this key opens. A row it does not open does not hide the others, and a write keeps it (see `write`).
    private func readDatabase(_ database: Database) -> [StoredVoice]? { snapshot(database: database)?.voices }

    private func readConnection(_ conn: Database.Connection) -> [StoredVoice]? { snapshot(connection: conn)?.voices }

    private func snapshot(database: Database? = nil, connection: Database.Connection? = nil) -> Snapshot? {
        let rows: [[Database.Value]]
        if let connection {
            guard let found = try? connection.rows("SELECT \(Self.columns) FROM known_voices") else { return nil }
            rows = found
        } else if let db = database ?? self.database {
            guard let found = try? db.read({ try $0.rows("SELECT \(Self.columns) FROM known_voices") }) else { return nil }
            rows = found
        } else {
            return Snapshot()
        }
        if rows.isEmpty { return Snapshot() }
        guard let key = key() else { return nil }
        var snapshot = Snapshot()
        for row in rows {
            if let voice = Self.decode(row, key: key) { snapshot.voices.append(voice) } else { snapshot.opaque.append(row) }
        }
        return snapshot
    }

    /// One row of `known_voices` opened with `key`. Nil when the row is not what the table holds or the key does not open it.
    private static func decode(_ row: [Database.Value], key: SymmetricKey) -> StoredVoice? {
        guard row.count >= 8,
              let id = row[0] as? String,
              let name = row[1] as? String,
              let sealedBase64 = row[2] as? String,
              let sealedData = Data(base64Encoded: sealedBase64),
              let box = try? AES.GCM.SealedBox(combined: sealedData),
              let plain = try? AES.GCM.open(box, using: key),
              let centroid = try? JSONDecoder().decode([Float].self, from: plain),
              let seconds = row[3] as? Double,
              let meetings = row[4] as? Int64,
              let created = row[5] as? Double,
              let updated = row[6] as? Double,
              let model = row[7] as? String else { return nil }
        return StoredVoice(id: id, name: name, centroid: centroid, seconds: seconds, confirmedMeetings: Int(meetings),
                           created: Date(timeIntervalSince1970: created), updated: Date(timeIntervalSince1970: updated), modelId: model)
    }

    @discardableResult
    /// Replaces this model's voices with `voices`. The rows of another model id stay: a Windows or Linux server and a Mac that share a
    /// database never delete each other's voices, and voices are only matched within one model id.
    private func write(_ own: [StoredVoice], connection: Database.Connection? = nil) -> Bool {
        // The rows this key does not open stay in the table as they are: a voice sealed under another computer's key is not lost
        // because a new voice was taught here.
        let current = database == nil ? nil : (connection.map { snapshot(connection: $0) } ?? snapshot())
        let others = (current?.voices ?? read(connection: connection) ?? []).filter { $0.modelId != modelId }
        let voices = own + others
        let kept = current?.opaque ?? []
        if let database {
            if let connection { return writeConnection(connection, voices, keeping: kept) }
            return writeDatabase(database, voices, keeping: kept)
        }
        guard let url else { return false }
        if voices.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return true
        }
        guard let key = key(), let plain = try? JSONEncoder.iso.encode(voices),
              let sealed = try? AES.GCM.seal(plain, using: key).combined else {
            NSLog("ironpet: could not encrypt the voice store")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sealed.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            NSLog("ironpet: could not write the voice store: \(error)")
            return false
        }
    }

    private func writeDatabase(_ database: Database, _ voices: [StoredVoice], keeping kept: [[Database.Value]]) -> Bool {
        if voices.isEmpty {
            do {
                try database.write { try Self.deleteReadable($0, keeping: kept) }
                return true
            } catch {
                NSLog("ironpet: could not clear known_voices: \(error)")
                return false
            }
        }
        guard let rows = sealRows(voices) else { return false }
        do {
            try database.write { db in try writeSealedRows(db, rows, keeping: kept) }
            return true
        } catch {
            NSLog("ironpet: could not write known_voices: \(error)")
            return false
        }
    }

    private func writeConnection(_ conn: Database.Connection, _ voices: [StoredVoice], keeping kept: [[Database.Value]]) -> Bool {
        if voices.isEmpty {
            do {
                try Self.deleteReadable(conn, keeping: kept)
                return true
            } catch {
                NSLog("ironpet: could not clear known_voices: \(error)")
                return false
            }
        }
        guard let rows = sealRows(voices) else { return false }
        do {
            try writeSealedRows(conn, rows, keeping: kept)
            return true
        } catch {
            NSLog("ironpet: could not write known_voices: \(error)")
            return false
        }
    }

    private func sealRows(_ voices: [StoredVoice]) -> [(StoredVoice, String)]? {
        guard let key = key() else {
            NSLog("ironpet: could not encrypt the voice store")
            return nil
        }
        var rows: [(StoredVoice, String)] = []
        rows.reserveCapacity(voices.count)
        for voice in voices {
            guard let plain = try? JSONEncoder().encode(voice.centroid),
                  let combined = try? AES.GCM.seal(plain, using: key).combined else {
                NSLog("ironpet: could not encrypt voice centroid")
                return nil
            }
            rows.append((voice, combined.base64EncodedString()))
        }
        return rows
    }

    /// Deletes every row except the ones in `kept`, which this key could not open.
    private static func deleteReadable(_ db: Database.Connection, keeping kept: [[Database.Value]]) throws {
        let ids = Set(kept.compactMap { $0[0] as? String })
        if ids.isEmpty { return try db.execute("DELETE FROM known_voices") }
        for row in try db.rows("SELECT id FROM known_voices") {
            if let id = row[0] as? String, !ids.contains(id) { try db.execute("DELETE FROM known_voices WHERE id = ?", [id]) }
        }
    }

    private func writeSealedRows(_ db: Database.Connection, _ rows: [(StoredVoice, String)], keeping kept: [[Database.Value]]) throws {
        try Self.deleteReadable(db, keeping: kept)
        for (voice, sealed) in rows {
            try db.execute(
                "INSERT OR REPLACE INTO known_voices (id, name, centroid_sealed, seconds, confirmed_meetings, created_at, updated_at, model_id) " +
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                [voice.id, voice.name, sealed, voice.seconds, voice.confirmedMeetings,
                 voice.created.timeIntervalSince1970, voice.updated.timeIntervalSince1970, voice.modelId]
            )
        }
    }
}

private extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

private extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// The words about voices that cannot be read, shared by the Mac's Settings, Meetings page and the desktop app's.
package enum VoiceKeyCopy {
    /// "3 voices from another computer can't be read. Their key stayed on that computer."
    package static func unreadable(_ count: Int) -> String {
        "\(count) \(count == 1 ? "voice" : "voices") from another computer can't be read. Their key stayed on that computer."
    }

    package static let steps = "On that computer, open Settings > Meetings and choose Copy voice key. Here, choose Enter voice key and paste it."

    /// The message under "Forget all voices?". It names the voices that cannot be read, since they go too.
    package static func forgetAll(unreadable count: Int) -> String {
        switch count {
        case 0: "This forgets every stored voice. It cannot be undone."
        case 1: "This forgets every stored voice, and deletes the 1 voice from another computer that cannot be read. It cannot be undone."
        default: "This forgets every stored voice, and deletes the \(count) voices from another computer that cannot be read. It cannot be undone."
        }
    }
}

/// The store's AES key, created on first use and kept in the secret store (service `ironpet.voiceprints`).
package struct VoiceStoreKey: Sendable {
    /// `mayCreate` answers whether a missing key may be made. A server that holds voices sealed under another computer's key says no, so it
    /// does not make a key that opens none of them and hides that they exist.
    package init(store: SecretStore, mayCreate: @escaping @Sendable () -> Bool = { true }) {
        self.store = store
        self.mayCreate = mayCreate
    }

    package var mayCreate: @Sendable () -> Bool

    package static let service = "ironpet.voiceprints"
    package static let account = "store-key"
    /// An automated run must never wait on a Keychain dialog, so `--test-mode` keeps a key for the process only.
    nonisolated(unsafe) private static var processKey: SymmetricKey?

    package var store: SecretStore

    /// What a read of the key found.
    package enum Outcome {
        case key(SymmetricKey)
        /// An item exists that this build may not read without a dialog, or the user denied it. Never answered with a new key,
        /// because that would replace the item and orphan every stored voice.
        case locked
        /// The secret store cannot keep a key at all.
        case unavailable
        /// There is no key, and voices exist that one would have to open. No key is made.
        case missing
    }

    /// With `allowingPrompt` false the read fails with `.locked` where the Keychain would ask the user.
    package func read(allowingPrompt: Bool) -> Outcome {
        if CommandLine.arguments.contains("--test-mode") {
            if Self.processKey == nil { Self.processKey = SymmetricKey(size: .bits256) }
            return .key(Self.processKey!)
        }
        let existing: Data?
        do {
            existing = try store.get(service: Self.service, account: Self.account, allowingPrompt: allowingPrompt)
        } catch {
            return .locked
        }
        if let existing, existing.count == 32 { return .key(SymmetricKey(data: existing)) }
        guard mayCreate() else { return .missing }
        let fresh = SymmetricKey(size: .bits256)
        guard (try? store.set(fresh.withUnsafeBytes { Data($0) }, service: Self.service, account: Self.account)) != nil else { return .unavailable }
        return .key(fresh)
    }

    /// Stores `key` as the store's key. Used when the user enters the key of the computer the voices came from.
    package func save(_ key: SymmetricKey) -> Bool {
        (try? store.set(key.withUnsafeBytes { Data($0) }, service: Self.service, account: Self.account)) != nil
    }

    package func load() -> SymmetricKey? {
        if case .key(let key) = read(allowingPrompt: true) { return key }
        return nil
    }
}

/// Keeps the voice key in memory once it has loaded, and keeps every Keychain read off the main thread. A read on the main thread
/// answers nil and starts the load on a background queue, so a Keychain dialog never stalls the app. Voices read as locked until the
/// key is in.
package final class VoiceKeyProvider: @unchecked Sendable { // `cached` and `loading` are touched only under `lock`.
    package init(key: VoiceStoreKey, isMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) {
        self.loader = key
        self.isMainThread = isMainThread
    }

    private let loader: VoiceStoreKey
    private let isMainThread: @Sendable () -> Bool
    private let lock = NSLock()
    private var cached: SymmetricKey?
    private var loading = false
    private var lockedByKeychain = false
    private var missing = false
    private var onLoad: (@Sendable () -> Void)?

    /// True once the key is in memory.
    package var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return cached != nil }

    /// True after a read the Keychain refused without a dialog, or that the user denied, and until a read succeeds.
    package var isLocked: Bool { lock.lock(); defer { lock.unlock() }; return lockedByKeychain }

    /// True when no key exists here and voices do, so the server made none. It ends when a key is entered.
    package var isMissing: Bool { lock.lock(); defer { lock.unlock() }; return missing }

    /// Makes `key` this computer's key, for the user's "Enter voice key" on a computer that has none.
    package func install(_ key: SymmetricKey) -> Bool {
        guard loader.save(key) else { return false }
        lock.lock()
        let first = cached == nil
        cached = key
        missing = false
        lockedByKeychain = false
        let callback = first ? onLoad : nil
        lock.unlock()
        if let callback { DispatchQueue.global(qos: .utility).async { callback() } }
        return true
    }

    /// The key for `VoiceStore`. Nil on the main thread until `warm` has finished.
    package func current() -> SymmetricKey? {
        lock.lock()
        let hit = cached
        lock.unlock()
        if let hit { return hit }
        if isMainThread() {
            warm(allowingPrompt: true)
            return nil
        }
        return fetch(allowingPrompt: true)
    }

    /// Runs on a background queue after the first time the key loads, never inline in the read that loaded it.
    package var didLoad: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onLoad }
        set { lock.lock(); onLoad = newValue; lock.unlock() }
    }

    /// Loads the key on a background queue.
    package func warm(allowingPrompt: Bool) {
        lock.lock()
        if cached != nil || loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = fetch(allowingPrompt: allowingPrompt)
            lock.lock(); loading = false; lock.unlock()
        }
    }

    private func fetch(allowingPrompt: Bool) -> SymmetricKey? {
        let outcome = loader.read(allowingPrompt: allowingPrompt)
        lock.lock()
        switch outcome {
        case .key(let key):
            let first = cached == nil
            cached = key
            lockedByKeychain = false
            missing = false
            let callback = first ? onLoad : nil
            lock.unlock()
            // Asynchronously: `current()` runs inside `VoiceStore`'s non-recursive lock, and the callback reads the store again.
            if let callback { DispatchQueue.global(qos: .utility).async { callback() } }
            return key
        case .locked: lockedByKeychain = true; lock.unlock(); return nil
        case .unavailable: lock.unlock(); return nil
        case .missing: missing = true; lock.unlock(); return nil
        }
    }
}
