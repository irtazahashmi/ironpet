import Foundation

/// Where secrets live, addressed by service and account. The Mac adapter is the Keychain.
package protocol SecretStore: Sendable {
    /// False for the `Unsupported` adapter, which `Platform.capabilities` reports.
    var isSupported: Bool { get }
    /// The stored value, or nil when there is none.
    func get(service: String, account: String) throws -> Data?
    /// Like `get`, but with `allowingPrompt` false the store must not show a dialog. It throws `SecretStoreError.interactionNeeded`
    /// when reading would need the user, for example after an update changed the app's code signature.
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data?
    /// Stores `value`, replacing any earlier one.
    func set(_ value: Data, service: String, account: String) throws
    /// Removes the value. Removing a missing one is not an error.
    func delete(service: String, account: String) throws
    /// The accounts stored under `service`, for moving items into the combined item. Reads names only, so it never asks the user.
    func accounts(service: String) throws -> [String]
}

/// Why a secret store did not hand over a value without asking the user.
package enum SecretStoreError: Error, Equatable {
    /// Reading needs the user to answer a system prompt, and the caller asked for no prompt.
    case interactionNeeded
    /// The user refused the system prompt. The store does not ask again in this run.
    case denied
}

extension SecretStore {
    package var isSupported: Bool { true }

    /// Stores that cannot list their items answer none.
    package func accounts(service: String) throws -> [String] { [] }

    /// Stores that never prompt ignore `allowingPrompt`.
    package func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        try get(service: service, account: account)
    }

    /// The value as trimmed text, or nil when it is missing, unreadable or blank. Callers that treat every failure as "no secret" use this.
    package func text(service: String, account: String) -> String? {
        guard let data = try? get(service: service, account: account) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Stores trimmed `text`, replacing any earlier value. Blank text removes it. Returns false when the store refused.
    @discardableResult
    package func save(text: String, service: String, account: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // `set` replaces the value in place. A failed write leaves the earlier value, where delete-then-add would lose it.
            guard !trimmed.isEmpty else {
                try delete(service: service, account: account)
                return true
            }
            try set(Data(trimmed.utf8), service: service, account: account)
            return true
        } catch {
            return false
        }
    }
}

/// Keeps secrets in memory. Tests use it, and `--test-mode` does, where a Keychain dialog would block an automated run.
package final class InMemorySecretStore: SecretStore, @unchecked Sendable { // `values` is touched only under `lock`.
    package init() {}

    private let lock = NSLock()
    private var values: [String: Data] = [:]

    package func get(service: String, account: String) throws -> Data? { lock.withLock { values["\(service)\u{0}\(account)"] } }
    package func set(_ value: Data, service: String, account: String) throws { lock.withLock { values["\(service)\u{0}\(account)"] = value } }
    package func delete(service: String, account: String) throws { lock.withLock { _ = values.removeValue(forKey: "\(service)\u{0}\(account)") } }
    package func accounts(service: String) throws -> [String] {
        lock.withLock { values.keys.compactMap { key in
            let parts = key.components(separatedBy: "\u{0}")
            return parts.count == 2 && parts[0] == service ? parts[1] : nil
        }.sorted() }
    }
}
