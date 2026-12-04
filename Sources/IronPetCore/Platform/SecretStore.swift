import Foundation
import IronPetKit

package struct UnsupportedSecretStore: SecretStore {
    package init() {}

    package var platform = PlatformName.current
    package var isSupported: Bool { false }
    private var error: CapabilityError { .unsupported(capability: "SecretStore", platform: platform) }
    package func get(service: String, account: String) throws -> Data? { throw error }
    package func set(_ value: Data, service: String, account: String) throws { throw error }
    package func delete(service: String, account: String) throws { throw error }
}
