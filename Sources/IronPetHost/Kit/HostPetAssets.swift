import Foundation
import IronPetCore
import IronPetKit

/// Pet sprite sheets and chat backgrounds in the host's data folder: `pets/` for the user's own, `backgrounds/` for the chat background,
/// and a folder of bundled sheets that ships with the app. The first of these that exists is the bundled folder: `IRONPET_PETS_DIR`,
/// `pets/` in the app's resources (`Contents/Resources/pets` of the macOS bundle), then `pets/` beside the executable (Linux and Windows).
struct HostPetAssets: PetAssets {
    var libraryFolder: URL
    var bundledFolder: URL?
    var backgroundsFolder: URL

    init(root: URL, resources: URL? = Bundle.main.resourceURL, executableFolder: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        libraryFolder = root.appendingPathComponent("pets")
        backgroundsFolder = root.appendingPathComponent("backgrounds")
        if let override = environment["IRONPET_PETS_DIR"], !override.isEmpty {
            bundledFolder = URL(fileURLWithPath: override)
        } else {
            // Only a folder that exists counts, so a resources folder without `pets/` falls through to the one beside the executable.
            let candidates = [resources, executableFolder].compactMap { $0?.appendingPathComponent("pets", isDirectory: true) }
            bundledFolder = candidates.first { var isFolder: ObjCBool = false; return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isFolder) && isFolder.boolValue }
        }
        // The default pet is Ghost, as on the Mac. A folder with no Ghost sheet gets the compiled-in one, so a fresh data folder has a pet.
        let hasGhost = PetLibrary.sheetFiles(in: bundledFolder).contains { $0.deletingPathExtension().lastPathComponent.lowercased() == "ghost" }
        if !hasGhost { bundledFolder = HostDefaultPet.install(into: root.appendingPathComponent("bundled-pets")) ?? bundledFolder }
    }

    var builtInNames: [String] { PetLibrary.builtInNames }

    func entries(current: String?) throws -> [PetEntry] {
        PetLibrary.entries(bundled: bundledFolder, library: libraryFolder, current: current)
    }

    func selectedID(in entries: [PetEntry], sprite: String?) -> String? { PetLibrary.selectedID(in: entries, sprite: sprite) }

    func select(_ entry: PetEntry, in config: inout Config) { PetLibrary.select(entry, in: &config) }

    func importSheet(_ source: URL) throws -> PetEntry {
        let copy = try PetLibrary.importSheet(source, into: libraryFolder)
        guard let atlas = Atlas.load(copy) else { throw PetLibrary.ImportError.notAnAtlas(source.lastPathComponent) }
        let name = PetLibrary.displayName(forStem: copy.deletingPathExtension().lastPathComponent)
        return PetEntry(id: PetLibrary.standardized(copy.path), name: name, url: copy, atlas: atlas)
    }

    func standardizedID(_ path: String) -> String { PetLibrary.standardized(path) }

    func sheetFiles() -> (bundled: [URL], library: [URL]) {
        (PetLibrary.sheetFiles(in: bundledFolder), PetLibrary.sheetFiles(in: libraryFolder))
    }

    func folderSignature() -> [String] {
        PetFolderSignature(folder: libraryFolder).items + (bundledFolder.map { PetFolderSignature(folder: $0).items } ?? [])
            + ((try? FileManager.default.contentsOfDirectory(atPath: backgroundsFolder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().map { "bg|\($0)" }
    }

    func importBackground(from source: URL, replacing: String?) throws -> String {
        // Resizing and decoding an image is a Mac adapter's work (ImageIO). The host serves a background but does not import one yet.
        throw CapabilityError.unsupported(capability: "chat background import", platform: PlatformName.current)
    }
}
