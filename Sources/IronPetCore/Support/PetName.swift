import Foundation

/// The name of the main pet, for text built off the main actor. `ConfigStore.shared` keeps it equal to `config.pet.name`.
package enum PetName {
    private final class Box: @unchecked Sendable { // `value` is touched only under `lock`.
        let lock = NSLock()
        var value = Config.Pet().name
    }

    private static let box = Box()

    /// The pet's current name. It is never empty.
    package static var current: String { box.lock.withLock { box.value } }

    package static func set(_ name: String) { box.lock.withLock { box.value = name } }

    /// What an agent or the user reads when the memory services are missing.
    package static var memoryUnavailable: String { "\(current)'s memory is not available right now" }

    /// What an automation, or a review that must not change anything, tells an agent that asks to edit memory files.
    package static var memoryFilesRefusal: String { "Automations may not edit \(current)'s memory files" }
}
