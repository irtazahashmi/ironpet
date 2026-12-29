import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// Where the host finds the bundled pet sheets: `IRONPET_PETS_DIR`, `pets/` in the app's resources (the macOS bundle), `pets/`
/// beside the executable (Linux and Windows), and the compiled-in Ghost when none of them exists.
@MainActor
final class HostPetAssetsTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    private func newFolder(_ name: String = "folder") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-pets-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url
    }

    /// `<parent>/pets` with the six sheets of the package, each a valid atlas.
    private func sixSheets(in parent: URL) throws -> URL {
        let pets = parent.appendingPathComponent("pets")
        try FileManager.default.createDirectory(at: pets, withIntermediateDirectories: true)
        for name in PetLibrary.builtInNames { try HostDefaultPet.png.write(to: pets.appendingPathComponent("\(name).png")) }
        return pets
    }

    private func names(_ assets: HostPetAssets) throws -> [String] {
        try assets.entries(current: nil).map(\.name)
    }

    private let sixNames = ["Ghost", "Mochi", "Hamster", "Panda", "Bunny", "Cat"]

    func testAResourcesFolderWithSixSheetsGivesSixBuiltInPetsInOrder() async throws {
        let resources = try newFolder("resources")
        let pets = try sixSheets(in: resources)
        let assets = HostPetAssets(root: try newFolder("root"), resources: resources, executableFolder: nil, environment: [:])
        XCTAssertEqual(assets.bundledFolder?.standardizedFileURL.path, pets.standardizedFileURL.path)
        let entries = try assets.entries(current: nil)
        XCTAssertEqual(entries.map(\.name), sixNames)
        XCTAssertEqual(entries.map { $0.url.lastPathComponent }, PetLibrary.builtInNames.map { "\($0).png" })
    }

    func testNoFolderGivesTheCompiledInGhostOnly() async throws {
        let root = try newFolder("root")
        let assets = HostPetAssets(root: root, resources: try newFolder("resources"), executableFolder: try newFolder("bin"), environment: [:])
        XCTAssertEqual(try names(assets), ["Ghost"])
        XCTAssertEqual(assets.bundledFolder?.standardizedFileURL.path, root.appendingPathComponent("bundled-pets").standardizedFileURL.path)
    }

    func testPetsBesideTheExecutableStillWork() async throws {
        let bin = try newFolder("bin")
        _ = try sixSheets(in: bin)
        // Linux and Windows have a resources folder without pets, or none.
        for resources in [try newFolder("resources"), nil] {
            let assets = HostPetAssets(root: try newFolder("root"), resources: resources, executableFolder: bin, environment: [:])
            XCTAssertEqual(try names(assets), sixNames)
        }
    }

    func testResourcesComeBeforeBesideTheExecutableAndTheEnvironmentBeforeBoth() async throws {
        let resources = try newFolder("resources"), bin = try newFolder("bin"), custom = try newFolder("custom")
        let inResources = try sixSheets(in: resources)
        _ = try sixSheets(in: bin)
        let first = HostPetAssets(root: try newFolder("root"), resources: resources, executableFolder: bin, environment: [:])
        XCTAssertEqual(first.bundledFolder?.standardizedFileURL.path, inResources.standardizedFileURL.path)
        try HostDefaultPet.png.write(to: custom.appendingPathComponent("ghost.png"))
        let second = HostPetAssets(root: try newFolder("root"), resources: resources, executableFolder: bin, environment: ["IRONPET_PETS_DIR": custom.path])
        XCTAssertEqual(second.bundledFolder?.standardizedFileURL.path, custom.standardizedFileURL.path)
        XCTAssertEqual(try names(second), ["Ghost"])
    }

    /// A pets file that is not a folder does not count, so the next candidate is used.
    func testAFileNamedPetsIsNotAFolder() async throws {
        let resources = try newFolder("resources"), bin = try newFolder("bin")
        try Data("x".utf8).write(to: resources.appendingPathComponent("pets"))
        _ = try sixSheets(in: bin)
        let assets = HostPetAssets(root: try newFolder("root"), resources: resources, executableFolder: bin, environment: [:])
        XCTAssertEqual(try names(assets), sixNames)
    }

    /// The pet a user picked is what the host shows after a restart, which is a new `HostPetAssets` on the same data folder.
    func testTheSelectedPetSurvivesANewInstance() async throws {
        let resources = try newFolder("resources"), root = try newFolder("root")
        _ = try sixSheets(in: resources)
        let first = HostPetAssets(root: root, resources: resources, executableFolder: nil, environment: [:])
        let bunny = try XCTUnwrap(try first.entries(current: nil).first { $0.name == "Bunny" })
        var config = Config()
        first.select(bunny, in: &config)
        XCTAssertEqual(config.pet.name, "Bunny")
        let sprite = try XCTUnwrap(config.pet.sprite)

        let second = HostPetAssets(root: root, resources: resources, executableFolder: nil, environment: [:])
        let entries = try second.entries(current: sprite)
        XCTAssertEqual(second.selectedID(in: entries, sprite: sprite), bunny.id)
        XCTAssertEqual(entries.first { $0.id == bunny.id }?.name, "Bunny")
    }
}
