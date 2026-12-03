import Foundation
import IronPetKit

/// The credential in the secret store (service `ironpet.composio`), never in `~/.ironpet`.
package struct ComposioCredentialStore: ComposioCredentialStoring {
    package init(store: SecretStore) {
        self.store = store
    }

    package static let service = "ironpet.composio"
    package static let account = "credential"

    package var store: SecretStore

    package static var unsupported: ComposioCredentialStore { ComposioCredentialStore(store: UnsupportedSecretStore()) }

    package func load() -> ComposioCredential? {
        // An automated run must never wait on a Keychain approval dialog.
        if CommandLine.arguments.contains("--test-mode") { return nil }
        guard let data = try? store.get(service: Self.service, account: Self.account) else { return nil }
        return try? JSONDecoder().decode(ComposioCredential.self, from: data)
    }

    @discardableResult
    package func save(_ credential: ComposioCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        do {
            try store.set(data, service: Self.service, account: Self.account)
            return true
        } catch {
            return false
        }
    }

    package func delete() {
        try? store.delete(service: Self.service, account: Self.account)
    }
}
