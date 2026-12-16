import Foundation
import IronPetKit

/// The credential in the secret store (service `ironpet.composio`), never in `~/.ironpet`.
package struct ComposioCredentialStore: ComposioCredentialStoring {
    /// With `keys`, an API key selected in Settings, API keys is the credential. Without one the credential is the item below, which
    /// holds a browser sign-in (and an API key from an earlier version until it moves).
    package init(store: SecretStore, keys: APIKeys? = nil) {
        self.store = store
        self.keys = keys
    }

    package static let service = "ironpet.composio"
    package static let account = "credential"

    package var store: SecretStore
    package var keys: APIKeys?

    package static var unsupported: ComposioCredentialStore { ComposioCredentialStore(store: UnsupportedSecretStore()) }

    package func load() -> ComposioCredential? {
        // An automated run must never wait on a Keychain approval dialog.
        if CommandLine.arguments.contains("--test-mode") { return nil }
        if let secret = keys?.selectedValue(for: .composio) { return ComposioCredential(kind: .apiKey, secret: secret) }
        guard let data = try? store.get(service: Self.service, account: Self.account) else { return nil }
        return try? JSONDecoder().decode(ComposioCredential.self, from: data)
    }

    @discardableResult
    package func save(_ credential: ComposioCredential) -> Bool {
        // An API key goes in the list. Only a sign-in is kept in this item.
        if credential.kind == .apiKey, let keys { return keys.saveOnMain(credential.secret, for: .composio) }
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        do {
            try store.set(data, service: Self.service, account: Self.account)
            return true
        } catch {
            return false
        }
    }

    package func delete() {
        keys?.clearOnMain(.composio)
        try? store.delete(service: Self.service, account: Self.account)
    }
}
