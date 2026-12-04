import Foundation
import Security

/// The key that encrypts the voices the phone has learned, kept in the Keychain and never moved by a backup. It is made on first use.
enum VoiceKeychain {
    private static let service = "dev.ironpet.remote.voiceprints"
    private static let account = "store-key"

    static func key() -> Data? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
        var read = base
        read[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 { return data }
        // A read that failed for another reason (the device is locked, say) must not replace a key that still exists.
        if status != errSecSuccess, status != errSecItemNotFound { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let fresh = Data(bytes)
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = fresh
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess ? fresh : nil
    }
}
