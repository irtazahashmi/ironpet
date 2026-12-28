import Foundation
import Security
import XCTest
@testable import IronPetHostKit
@testable import IronPetCore

/// A keychain file in a temporary folder, never on the search list, deleted with `remove()`. Its items are made by the test process,
/// so reading them shows no dialog.
final class TestKeychain {
    let folder: URL
    let path: String
    let keychain: SecKeychain

    init() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-keychain-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("test.keychain").path
        self.folder = folder
        self.path = path
        let password = "made-up-test-password"
        var created: SecKeychain?
        let status = password.withCString { SecKeychainCreate(path, UInt32(strlen($0)), $0, false, nil, &created) }
        guard status == errSecSuccess, let created else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        keychain = created
    }

    func remove() {
        SecKeychainDelete(keychain)
        try? FileManager.default.removeItem(at: folder)
    }

    func store(interactive: Bool = false) -> HostKeychainSecretStore { HostKeychainSecretStore(keychain: keychain, interactive: interactive) }

    /// Adds a generic password whose access list trusts no application, so reading it would ask the user.
    func addItemTrustingNobody(service: String, account: String, value: Data) throws {
        var access: SecAccess?
        guard SecAccessCreate("test item" as CFString, [] as CFArray, &access) == errSecSuccess, let access else { throw NSError(domain: "access", code: 1) }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
                                   kSecValueData as String: value, kSecAttrAccess as String: access, kSecUseKeychain as String: keychain]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    /// Everything observable about the items of `services`: value, attributes and access list. Two equal snapshots mean the items did not change.
    func snapshot(services: [String]) throws -> [String] {
        var lines: [String] = []
        for service in services {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecMatchSearchList as String: [keychain],
                                        kSecReturnRef as String: true, kSecReturnAttributes as String: true,
                                        kSecMatchLimit as String: kSecMatchLimitAll]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            for row in rows.sorted(by: { ($0[kSecAttrAccount as String] as? String ?? "") < ($1[kSecAttrAccount as String] as? String ?? "") }) {
                var attributes = row
                let ref = attributes.removeValue(forKey: kSecValueRef as String)
                var valueQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                                 kSecAttrAccount as String: row[kSecAttrAccount as String] as Any, kSecMatchSearchList as String: [keychain],
                                                 kSecReturnData as String: true]
                valueQuery[kSecAttrService as String] = service
                var data: CFTypeRef?
                _ = SecItemCopyMatching(valueQuery as CFDictionary, &data)
                attributes["value"] = (data as? Data)?.base64EncodedString() ?? ""
                let access = ref.map { try? Self.accessDescription($0 as! SecKeychainItem) } ?? nil
                let sorted = attributes.keys.sorted().map { "\($0)=\(attributes[$0].map { "\($0)" } ?? "")" }
                lines.append("\(service) \(sorted.joined(separator: ";")) access=\(access ?? "none")")
            }
        }
        return lines
    }

    private static func accessDescription(_ item: SecKeychainItem) throws -> String {
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access else { throw NSError(domain: "access", code: 2) }
        var list: CFArray?
        guard SecAccessCopyACLList(access, &list) == errSecSuccess, let acls = list as? [SecACL] else { throw NSError(domain: "acl", code: 3) }
        var parts: [String] = []
        for acl in acls {
            var applications: CFArray?
            var description: CFString?
            var selector = SecKeychainPromptSelector()
            _ = SecACLCopyContents(acl, &applications, &description, &selector)
            let authorizations = (SecACLCopyAuthorizations(acl) as? [String] ?? []).sorted().joined(separator: ",")
            let apps = (applications as? [SecTrustedApplication] ?? []).map { app -> String in
                var data: CFData?
                _ = SecTrustedApplicationCopyData(app, &data)
                return (data as Data?)?.base64EncodedString() ?? ""
            }
            parts.append("\(authorizations)|\(description.map { $0 as String } ?? "")|\(selector)|\(apps.joined(separator: ","))")
        }
        return parts.joined(separator: "#")
    }
}

/// Runs blocking work off the main thread, as the import route does.
func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in DispatchQueue.global().async { continuation.resume(returning: work()) } }
}
