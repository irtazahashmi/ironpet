import IronPetKit
import SwiftUI

/// The name the phone shows for the user's pet in its own texts ("Ask Mochi").
enum PetDisplayName {
    /// What a text says when no name is known yet.
    static let unnamed = "your pet"

    /// The Mac's pet when it is loaded, else the name of the synced `pet` record, else the last name the phone saw from the Mac.
    /// Without any of them a phone with a Mac paired says "your pet". An unpaired phone shows the bundled Ghost, like its pet picker.
    static func resolve(mac: String?, synced: String?, lastKnown: String?, paired: Bool) -> String {
        for name in [mac, synced, lastKnown] {
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        return paired ? unnamed : SyncedPet.ghost.name
    }

    /// The name at the start of a sentence or in a header: "your pet" becomes "Your pet".
    static func capitalized(_ name: String) -> String {
        name == unnamed ? "Your pet" : name
    }

    /// The Sent notice the models show after an Ask.
    static func sentNotice(_ name: String) -> String { "Sent to \(name). The answer is in the chat on your Mac." }
}

private struct PetNameKey: EnvironmentKey {
    static let defaultValue = PetDisplayName.unnamed
}

extension EnvironmentValues {
    /// The pet's name for texts, set by the tabs from the Mac's pet, the synced record and the last saved name.
    var petName: String {
        get { self[PetNameKey.self] }
        set { self[PetNameKey.self] = newValue }
    }
}
