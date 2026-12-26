import CoreGraphics
import Foundation
import IronPetKit
import SwiftUI

/// The pets a phone that runs on its own can pick: the six the Mac bundles, drawn into the app by the "Draw pets" build phase.
struct StandalonePet: Identifiable, Equatable {
    let id: String
    let name: String
    let atlas: Atlas?

    static func == (lhs: StandalonePet, rhs: StandalonePet) -> Bool { lhs.id == rhs.id }

    /// The sheets in the app, in the order of the Mac's lineup. A missing or unreadable sheet is left out.
    static func bundled(in bundle: Bundle = .main) -> [StandalonePet] {
        let folder = bundle.resourceURL?.appendingPathComponent("pets")
        return ["ghost", "mochi", "hamster", "panda", "bunny", "cat"].compactMap { stem in
            guard let folder, let atlas = Atlas.load(folder.appendingPathComponent(stem + ".png")) else { return nil }
            return StandalonePet(id: stem, name: stem.prefix(1).uppercased() + stem.dropFirst(), atlas: atlas)
        }
    }

    var face: CGImage? { PetAvatar.face(of: atlas) }
}

/// The pet step: pick one of the pets and give it a name. Nothing is drawn, because drawing a new pet needs a coding agent.
struct StandalonePetStep: View {
    @Binding var petID: String
    @Binding var petName: String
    let pets: [StandalonePet]

    var body: some View {
        Section("Pick your pet") {
            if pets.isEmpty {
                Label("The pets could not be loaded. The pet symbol shows instead.", systemImage: SharedSymbols.warning).font(.footnote)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(pets) { pet in
                            Button { petID = pet.id; if petName.isEmpty || pets.map(\.name).contains(petName) { petName = pet.name } } label: {
                                VStack {
                                    Group {
                                        if let face = pet.face { Image(decorative: face, scale: 1).resizable().interpolation(.none).scaledToFit() }
                                        else { Image(systemName: SharedSymbols.pet).resizable().scaledToFit().padding(12) }
                                    }.frame(width: 64, height: 64)
                                    Text(pet.name).font(.caption)
                                }
                                .padding(8)
                                .background(petID == pet.id ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("pet-\(pet.id)")
                            .accessibilityAddTraits(petID == pet.id ? .isSelected : [])
                        }
                    }
                }
            }
            TextField("Name", text: $petName).accessibilityIdentifier("pet-name")
        }
    }
}
