import Foundation
import IronPetKit
import Security

/// Stores the Apple Watch's `WatchPairingPayload` (including its device token) in the watch's Keychain.
/// Readable after first unlock, never synced via iCloud Keychain, never backed up to another device, and never logged.
final class WatchKeychainStore: WatchCredentialStore {
    let service: String
    let account = "watch-pairing"

    init(service: String = "dev.ironpet.watch") {
        self.service = service
    }

    struct KeychainError: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain refused the watch token (error \(status))." }
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private static func addQuery(service: String, account: String, data: Data) -> [String: Any] {
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return query
    }

    func load() -> WatchPairingPayload? {
        var query = Self.baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(WatchPairingPayload.self, from: data)
    }

    func save(_ payload: WatchPairingPayload) throws {
        let data = try JSONEncoder().encode(payload)
        delete()
        let status = SecItemAdd(Self.addQuery(service: service, account: account, data: data) as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete() {
        SecItemDelete(Self.baseQuery(service: service, account: account) as CFDictionary)
    }
}
