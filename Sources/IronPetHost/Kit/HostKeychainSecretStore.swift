import Foundation
import IronPetCore
import IronPetKit
#if os(macOS)
import Security

/// The Mac server's Keychain adapter: generic passwords in the login keychain, or in the keychain file a test names.
///
/// A store never opens a hidden dialog unless it was made with `interactive`, which only the one-time read of the Swift app's items
/// is. Without it, every read sets `kSecUseAuthenticationUIFail` and turns `SecKeychainSetUserInteractionAllowed` off first. Either
/// alone is not enough: the query flag still showed a dialog and left the server blocked in `securityd` (#1272). An item whose access
/// list does not trust this binary then fails with `errSecAuthFailed` or `errSecInteractionNotAllowed`, which is `interactionNeeded`.
struct HostKeychainSecretStore: SecretStore, @unchecked Sendable { // `SecKeychain` is an immutable handle.
    struct Failure: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)" }
    }

    /// Nil uses the user's keychain search list. A test names its own keychain file.
    let keychain: SecKeychain?
    let interactive: Bool

    /// What reads an item. Tests replace it to answer a status the Keychain gives for an item that trusts no application.
    let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus

    init(keychain: SecKeychain? = nil, interactive: Bool = false,
         copyMatching: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemCopyMatching($0, $1) }) {
        self.keychain = keychain
        self.interactive = interactive
        self.copyMatching = copyMatching
    }

    /// `SecKeychainSetUserInteractionAllowed` is process-wide, so the setting and the query that depends on it run under one lock.
    /// A read that waits for the user holds it, and other Keychain calls of this server wait behind it. Only the import does that,
    /// while the app shows its take-over screen.
    private static let gate = NSLock()

    /// The keychain file at `path`, or nil when the file does not open.
    static func open(path: String, interactive: Bool = false) -> HostKeychainSecretStore? {
        var opened: SecKeychain?
        guard SecKeychainOpen(path, &opened) == errSecSuccess, let opened else { return nil }
        return HostKeychainSecretStore(keychain: opened, interactive: interactive)
    }

    private func match(_ service: String, _ account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return query
    }

    /// Runs one Keychain call with the interaction setting this store needs, and restores the setting after.
    private func withInteraction<T>(_ allowed: Bool, _ call: () -> T) -> T {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        SecKeychainSetUserInteractionAllowed(allowed)
        defer { SecKeychainSetUserInteractionAllowed(false) }
        return call()
    }

    func get(service: String, account: String) throws -> Data? {
        try get(service: service, account: account, allowingPrompt: interactive)
    }

    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        let mayAsk = interactive && allowingPrompt
        var query = match(service, account)
        query[kSecReturnData as String] = true
        if !mayAsk { query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        var result: CFTypeRef?
        let status = withInteraction(mayAsk) { copyMatching(query as CFDictionary, &result) }
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        case errSecAuthFailed, errSecInteractionNotAllowed:
            if mayAsk { throw SecretStoreError.denied }
            throw SecretStoreError.interactionNeeded
        case errSecUserCanceled: throw SecretStoreError.denied
        default: throw Failure(status: status)
        }
    }

    /// Updates the item in place, and adds it when none exists. Never opens a dialog.
    func set(_ value: Data, service: String, account: String) throws {
        let update = withInteraction(false) {
            SecItemUpdate(match(service, account) as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        }
        if update == errSecSuccess { return }
        if update == errSecAuthFailed || update == errSecInteractionNotAllowed { throw SecretStoreError.interactionNeeded }
        guard update == errSecItemNotFound else { throw Failure(status: update) }
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account, kSecValueData as String: value]
        if let keychain { item[kSecUseKeychain as String] = keychain }
        let status = withInteraction(false) { SecItemAdd(item as CFDictionary, nil) }
        if status == errSecAuthFailed || status == errSecInteractionNotAllowed { throw SecretStoreError.interactionNeeded }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    /// Lists account names from the items' attributes. The values are not read, so the Keychain shows no dialog.
    func accounts(service: String) throws -> [String] {
        var query = match(service, "")
        query[kSecAttrAccount as String] = nil
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: AnyObject?
        let status = withInteraction(false) { SecItemCopyMatching(query as CFDictionary, &result) }
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return ((result as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    func delete(service: String, account: String) throws {
        let status = withInteraction(false) { SecItemDelete(match(service, account) as CFDictionary) }
        if status == errSecAuthFailed || status == errSecInteractionNotAllowed { throw SecretStoreError.interactionNeeded }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
#endif
