import Foundation
import Security

/// Removes what the agent that used to run on the phone stored: its provider keys and the Composio sign-in in the Keychain, and its
/// choices in `UserDefaults`. It runs once. The pairing, the phone's database and the voice settings stay.
enum LegacyAgentCleanup {
    /// The Keychain services of the provider keys (`KeychainAgentKeyStore`) and of the Composio credential (`KeychainComposioStore`).
    static let keychainServices = ["dev.ironpet.remote.agent", "dev.ironpet.remote.composio"]
    /// Keys the agent alone used. Every key that starts with `phoneAgent.` goes as well: the switch, provider, model and approval choices.
    static let defaultsKeys = ["standalone.routing", "standalone.onboarding", "standalone.aboutYou"]
    static let defaultsPrefix = "phoneAgent."
    /// Set once the cleanup ran, so the next launch skips it.
    static let doneKey = "legacyAgent.removed"

    /// Runs the cleanup unless it ran before. `removeService` deletes every Keychain item of one service.
    static func run(defaults: UserDefaults = .standard, removeService: (String) -> Void = removeKeychainService) {
        guard !defaults.bool(forKey: doneKey) else { return }
        for service in keychainServices { removeService(service) }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(defaultsPrefix) || defaultsKeys.contains(key) {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: doneKey)
    }

    static func removeKeychainService(_ service: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}
