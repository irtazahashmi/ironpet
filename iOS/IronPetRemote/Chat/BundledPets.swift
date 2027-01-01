import CoreGraphics
import Foundation
import IronPetKit

/// The six pets the Mac bundles, drawn into the app by the "Draw pets" build phase. The avatar of a chat is the pet's face.
struct BundledPet: Identifiable, Equatable {
    let id: String
    let name: String
    let atlas: Atlas?

    static func == (lhs: BundledPet, rhs: BundledPet) -> Bool { lhs.id == rhs.id }

    /// The sheets in the app, in the order of the Mac's lineup. A missing or unreadable sheet is left out.
    static func bundled(in bundle: Bundle = .main) -> [BundledPet] {
        let folder = bundle.resourceURL?.appendingPathComponent("pets")
        return ["ghost", "mochi", "hamster", "panda", "bunny", "cat"].compactMap { stem in
            guard let folder, let atlas = Atlas.load(folder.appendingPathComponent(stem + ".png")) else { return nil }
            return BundledPet(id: stem, name: stem.prefix(1).uppercased() + stem.dropFirst(), atlas: atlas)
        }
    }

    var face: CGImage? { PetAvatar.face(of: atlas) }
}
