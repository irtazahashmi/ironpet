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

/// The voices ironpet has been taught, in its own file in Application Support. The file is AES-GCM encrypted with a key
/// in the Keychain, so it is useless when copied off the Mac, and it holds no audio and no transcript text.
package final class VoiceStore {
    /// The embedding model the centroids belong to. A different id makes every stored centroid meaningless.
    package static let currentModelId = "fluidaudio-offline-wespeaker-256-v1"

    package static let defaultURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let folder = base.appendingPathComponent(ProcessInfo.processInfo.environment["IRONPET_ROOT"] != nil ? "IronPet-test" : "IronPet", isDirectory: true)
        return folder.appendingPathComponent("voices.enc")
    }()

    /// A store whose key never loads, for owners `AppDelegate` has not wired yet and for tests that do not teach voices.
    package static var unwired: VoiceStore { VoiceStore(url: defaultURL, key: { nil }) }

    private let url: URL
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

    package init(url: URL, key: @escaping () -> SymmetricKey?, modelId: String = VoiceStore.currentModelId) {
        self.url = url
        self.key = key
        self.modelId = modelId
    }

    /// Voices from the current embedding model. A store written by another model is ignored, and removed on the next write.
    package func voices() -> [StoredVoice] {
        lock.lock()
        defer { lock.unlock() }
        return (read() ?? []).filter { $0.modelId == modelId }
    }

    /// True when a store file exists, readable or not. Settings uses it to keep "Forget all voices" available for a file that cannot be read.
    package var hasFile: Bool { FileManager.default.fileExists(atPath: url.path) }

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

    /// Deletes the file, so nothing is left to recover.
    package func forgetAll() {
        lock.lock()
        try? FileManager.default.removeItem(at: url)
        lock.unlock()
        observer?(.removedAll)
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
    /// read or written, which leaves it as it is.
    package func applySynced(_ incoming: [StoredVoice], removing: [String]) -> SyncOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = read() else {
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
        guard all == stored.filter({ $0.modelId == modelId }) || write(all) else { return nil }
        return outcome
    }

    // MARK: File

    /// Nil when a file exists but cannot be decrypted or decoded, so a caller never overwrites it with a shorter list.
    private func read() -> [StoredVoice]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let key = key(), let data = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return try? JSONDecoder.iso.decode([StoredVoice].self, from: plain)
    }

    @discardableResult
    private func write(_ voices: [StoredVoice]) -> Bool {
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
}

private extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

private extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// The store's AES key, created on first use and kept in the secret store (service `ironpet.voiceprints`).
package struct VoiceStoreKey: Sendable {
    package init(store: SecretStore) {
        self.store = store
    }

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
        let fresh = SymmetricKey(size: .bits256)
        guard (try? store.set(fresh.withUnsafeBytes { Data($0) }, service: Self.service, account: Self.account)) != nil else { return .unavailable }
        return .key(fresh)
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
    private var onLoad: (@Sendable () -> Void)?

    /// True once the key is in memory.
    package var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return cached != nil }

    /// True after a read the Keychain refused without a dialog, or that the user denied, and until a read succeeds.
    package var isLocked: Bool { lock.lock(); defer { lock.unlock() }; return lockedByKeychain }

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
            let callback = first ? onLoad : nil
            lock.unlock()
            // Asynchronously: `current()` runs inside `VoiceStore`'s non-recursive lock, and the callback reads the store again.
            if let callback { DispatchQueue.global(qos: .utility).async { callback() } }
            return key
        case .locked: lockedByKeychain = true; lock.unlock(); return nil
        case .unavailable: lock.unlock(); return nil
        }
    }
}
