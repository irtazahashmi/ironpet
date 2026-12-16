import Foundation
import IronPetKit

/// Every secret the Mac keeps, in one item of a backing store (the Keychain). Callers keep addressing a secret by service and account.
///
/// - The item is read once per run and kept in memory. Reads that start together wait for that one read, so there is at most one
///   system prompt. A read on the main thread never prompts.
/// - A prompt the user refuses is not repeated, and a read that found the item needs the user does not prompt by itself: later reads
///   throw `SecretStoreError.interactionNeeded` until `unlock()`.
/// - A write needs a successful read first. "Locked" and "unreadable" are never taken for "empty", so a write cannot replace an item
///   that was not read. Writes run one at a time and update the item in place.
/// - Items that earlier versions saved one by one (`legacy`) are read through until `migrateLegacy` has moved them. It deletes an old
///   item only after the combined item has been written and read back.
package final class CombinedSecretStore: SecretStore, @unchecked Sendable { // State is touched only under `lock`; backing calls run under `io`.
    package static let service = "ironpet"
    package static let account = "secrets"

    /// The services earlier versions used, one item per secret. The Sentry token is not here: a script the user runs reads it.
    package static let legacyServices = [
        "ironpet.api-keys", "ironpet.voice", "ironpet.builtin-agent", "ironpet.composio", "ironpet.telegram",
        "ironpet.voiceprints", "ironpet.sync-peer", "ironpet.sync-peer.forget",
    ]

    package enum Access: Equatable, Sendable {
        /// Nothing has read the item yet.
        case notRead
        case ready
        /// Reading needs the user, or the user refused. Features wait. `unlock()` asks once.
        case needsUnlock
        /// The item exists and could not be read or understood. Nothing is written.
        case unreadable
    }

    package struct Migration: Equatable, Sendable {
        /// Old items now in the combined item and deleted.
        package var moved = 0
        /// Old items left where they were, because they could not be read now.
        package var kept = 0
        /// False when the combined item could not be read or the write did not read back. Nothing was deleted.
        package var completed = true
    }

    private struct Key: Hashable, Sendable {
        let service: String
        let account: String
        var text: String { "\(service)\u{0}\(account)" }
    }

    private struct Payload: Codable, Equatable {
        var version = 1
        var items: [String: Data] = [:]
        /// Keys the app saved or deleted after an earlier version's item existed. That item is stale: it is never read, and the
        /// migration deletes it.
        var superseded: [String] = []
    }

    package init(backing: any SecretStore, legacy: (any SecretStore)? = nil, onMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) {
        self.backing = backing
        self.legacy = legacy
        self.onMainThread = onMainThread
    }

    private let backing: any SecretStore
    private let legacy: (any SecretStore)?
    private let onMainThread: @Sendable () -> Bool
    private let lock = NSLock()
    private let io = NSLock()
    private var payload: Payload?
    private var stateAccess = Access.notRead
    private var denied = false
    private var legacyDenied = Set<Key>()
    private var legacyKnown: Set<Key>?
    /// Called after `access` changes, on the thread that changed it.
    package var didChangeAccess: (@Sendable (Access) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }
    private var handler: (@Sendable (Access) -> Void)?

    package var access: Access { lock.withLock { stateAccess } }

    private func setAccess(_ new: Access) {
        let call: (@Sendable (Access) -> Void)? = lock.withLock {
            guard stateAccess != new else { return nil }
            stateAccess = new
            return handler
        }
        call?(new)
    }

    // MARK: SecretStore

    package var isSupported: Bool { backing.isSupported }

    package func get(service: String, account: String) throws -> Data? {
        try get(service: service, account: account, allowingPrompt: true)
    }

    package func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        let key = Key(service: service, account: account)
        let current = try load(allowingPrompt: allowingPrompt)
        if let value = current.items[key.text] { return value }
        if current.superseded.contains(key.text) { return nil }
        return try legacyValue(key, allowingPrompt: allowingPrompt)
    }

    package func set(_ value: Data, service: String, account: String) throws {
        let key = Key(service: service, account: account)
        try write { payload in
            payload.items[key.text] = value
            supersede(key, in: &payload)
        }
    }

    package func delete(service: String, account: String) throws {
        let key = Key(service: service, account: account)
        try write { payload in
            payload.items[key.text] = nil
            supersede(key, in: &payload)
        }
    }

    package func accounts(service: String) throws -> [String] {
        let current = try load(allowingPrompt: true)
        let prefix = "\(service)\u{0}"
        return current.items.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    // MARK: Reading and writing the item

    /// The decoded item. One read serves every caller: later callers wait on `io`, then find it cached.
    private func load(allowingPrompt: Bool) throws -> Payload {
        if let cached = lock.withLock({ payload }) { return cached }
        if allowingPrompt, lock.withLock({ denied }) { throw SecretStoreError.interactionNeeded }
        guard lockIO() else { throw SecretStoreError.interactionNeeded }
        defer { io.unlock() }
        return try loadLocked(allowingPrompt: allowingPrompt)
    }

    /// Takes `io`. The main thread only tries: another thread may hold it through a system prompt, and the main thread never waits on one.
    private func lockIO() -> Bool {
        if onMainThread() { return io.try() }
        io.lock()
        return true
    }

    /// With `io` held.
    private func loadLocked(allowingPrompt: Bool) throws -> Payload {
        if let cached = lock.withLock({ payload }) { return cached }
        let mayPrompt = allowingPrompt && !lock.withLock({ denied }) && !onMainThread()
        do {
            let data = try backing.get(service: Self.service, account: Self.account, allowingPrompt: mayPrompt)
            let parsed = try data.map { try JSONDecoder().decode(Payload.self, from: $0) } ?? Payload()
            lock.withLock { payload = parsed }
            setAccess(.ready)
            return parsed
        } catch SecretStoreError.interactionNeeded {
            // A read that was not allowed to prompt found that the item needs the user. From here only `unlock()` asks, so a feature
            // that reads in the background does not open a dialog of its own before the user pressed the one button.
            lock.withLock { denied = true }
            setAccess(.needsUnlock)
            throw SecretStoreError.interactionNeeded
        } catch SecretStoreError.denied {
            lock.withLock { denied = true }
            setAccess(.needsUnlock)
            throw SecretStoreError.interactionNeeded
        } catch {
            setAccess(.unreadable)
            throw error
        }
    }

    /// Reads the item (it must be readable), applies `change`, and writes the result in place. The cache changes only after the
    /// backing store accepted the write.
    private func write(_ change: (inout Payload) -> Void) throws {
        guard lockIO() else { throw SecretStoreError.interactionNeeded }
        defer { io.unlock() }
        var next = try loadLocked(allowingPrompt: true)
        let before = next
        change(&next)
        guard next != before else { return }
        try backing.set(JSONEncoder().encode(next), service: Self.service, account: Self.account)
        lock.withLock { payload = next }
    }

    private func supersede(_ key: Key, in payload: inout Payload) {
        guard legacyKeys().contains(key), !payload.superseded.contains(key.text) else { return }
        payload.superseded.append(key.text)
    }

    // MARK: Items of earlier versions

    private func legacyKeys() -> Set<Key> {
        if let known = lock.withLock({ legacyKnown }) { return known }
        guard let legacy else { return [] }
        var keys = Set<Key>()
        var listed = true
        for service in Self.legacyServices {
            do {
                for account in try legacy.accounts(service: service) { keys.insert(Key(service: service, account: account)) }
            } catch { listed = false }
        }
        // A listing that failed is not remembered as "no old items": the next call lists again.
        if listed { lock.withLock { legacyKnown = keys } }
        return keys
    }

    private func legacyValue(_ key: Key, allowingPrompt: Bool) throws -> Data? {
        guard let legacy, legacyKeys().contains(key) else { return nil }
        // An old item has its own access list, so a read of it could prompt once per item. Only `unlock()` asks, for all of them in
        // one go. Until then an old item that needs the user answers `interactionNeeded`.
        return try legacy.get(service: key.service, account: key.account, allowingPrompt: false)
    }

    /// Moves the old items into the combined item. With `allowingPrompt` false it moves what the app may read without a dialog and
    /// keeps the rest. Safe to run again after a crash: it writes the union, reads it back, and only then deletes.
    @discardableResult
    package func migrateLegacy(allowingPrompt: Bool) -> Migration {
        guard let legacy else { return Migration() }
        io.lock()
        defer { io.unlock() }
        var result = Migration()
        guard let current = try? loadLocked(allowingPrompt: allowingPrompt) else {
            result.completed = false
            return result
        }
        var next = current
        var delete: [Key] = []
        var needsUser = false
        for key in legacyKeys().sorted(by: { $0.text < $1.text }) {
            if current.superseded.contains(key.text) {
                delete.append(key)
                continue
            }
            let mayPrompt = allowingPrompt && !lock.withLock({ legacyDenied.contains(key) }) && !onMainThread()
            let value: Data?
            do {
                value = try legacy.get(service: key.service, account: key.account, allowingPrompt: mayPrompt)
            } catch {
                if case SecretStoreError.denied = error { lock.withLock { _ = legacyDenied.insert(key) } }
                if case SecretStoreError.interactionNeeded = error { needsUser = true }
                if case SecretStoreError.denied = error { needsUser = true }
                result.kept += 1
                continue
            }
            guard let value else { continue }
            // A value already in the combined item is either this item's earlier move, or newer. Either way this item is not needed.
            if current.items[key.text] == nil { next.items[key.text] = value }
            delete.append(key)
        }
        // An old item that waits for the user shows the one "Keychain access needed" state, so the one button can ask for it.
        if needsUser { setAccess(.needsUnlock) }
        if next != current {
            do {
                try backing.set(JSONEncoder().encode(next), service: Self.service, account: Self.account)
                let back = try backing.get(service: Self.service, account: Self.account, allowingPrompt: false)
                guard let back, (try? JSONDecoder().decode(Payload.self, from: back))?.items == next.items else { throw CocoaError(.fileReadCorruptFile) }
            } catch {
                // The old items stay. The cache keeps what was read, so nothing in memory claims the write happened.
                result.completed = false
                return result
            }
            lock.withLock { payload = next }
        }
        var cleared = next
        for key in delete {
            do {
                try legacy.delete(service: key.service, account: key.account)
                result.moved += 1
                cleared.superseded.removeAll { $0 == key.text }
            } catch {
                result.kept += 1
            }
        }
        if cleared != next, (try? backing.set(JSONEncoder().encode(cleared), service: Self.service, account: Self.account)) != nil {
            lock.withLock { payload = cleared }
        }
        lock.withLock { legacyKnown = nil }
        if allowingPrompt, !needsUser, access == .needsUnlock { setAccess(.ready) }
        return result
    }

    /// The one Keychain prompt: reads the item with the dialog allowed (once), then moves the old items, which may ask once each.
    /// Call it off the main thread. Returns the access afterwards.
    @discardableResult
    package func unlock() -> Access {
        lock.withLock {
            denied = false
            legacyDenied = []
        }
        _ = try? load(allowingPrompt: true)
        // The item may be readable while an old item still waits for the user, so go by the cache, not by `access`.
        if lock.withLock({ payload != nil }) { migrateLegacy(allowingPrompt: true) }
        return access
    }
}
