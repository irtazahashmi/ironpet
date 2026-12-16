import Foundation
import IronPetKit

/// The transcription server's API key, kept in the secret store (service `ironpet.voice`) and never written to
/// `~/.ironpet`. Same approach as the Sentry token.
package struct VoiceKey: Sendable {
    /// With `keys` the key comes from the list in Settings, API keys (and an older item that has not moved yet). Without it the
    /// key is the one item of earlier versions, as on a host with no Settings.
    package init(store: SecretStore, keys: APIKeys? = nil) {
        self.store = store
        self.keys = keys
    }

    package static let service = "ironpet.voice"
    package static let account = "api-key"

    package var store: SecretStore
    package var keys: APIKeys?

    /// A key that never finds anything, for owners `AppDelegate` has not wired yet and for tests that do not need a key.
    package static var unsupported: VoiceKey { VoiceKey(store: UnsupportedSecretStore()) }

    package func load() -> String? {
        // An automated run must never wait on a Keychain approval dialog. The test server needs no key.
        if CommandLine.arguments.contains("--test-mode") { return nil }
        if let keys { return keys.value(for: .voice) }
        return store.text(service: Self.service, account: Self.account)
    }

    package var isSet: Bool { load() != nil }

    /// Stores `key`, replacing any earlier one. An empty key removes it.
    @discardableResult
    package func save(_ key: String) -> Bool {
        // With a list the change runs on the main actor; every caller that has a list is a view or a remote handler there.
        if let keys { return keys.saveOnMain(key, for: .voice) }
        return store.save(text: key, service: Self.service, account: Self.account)
    }

    package func delete() {
        if let keys { keys.clearOnMain(.voice); return }
        try? store.delete(service: Self.service, account: Self.account)
    }
}
