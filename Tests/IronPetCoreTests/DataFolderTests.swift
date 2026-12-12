import XCTest
@testable import IronPetCore

final class DataFolderTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/ana")

    func testMacAndOtherPlatformsUseTheDotFolderInHome() {
        for platform in [DataFolder.Platform.macOS, .other] {
            XCTAssertEqual(DataFolder.resolve(environment: [:], home: home, platform: platform).path, "/Users/ana/.ironpet")
        }
    }

    func testWindowsUsesLocalAppDataIronPet() {
        let root = DataFolder.resolve(environment: ["LOCALAPPDATA": "/data/Local"], home: home, platform: .windows)
        XCTAssertEqual(root.path, "/data/Local/IronPet")
    }

    func testWindowsWithoutLocalAppDataFallsBackToTheProfile() {
        let root = DataFolder.resolve(environment: [:], home: home, platform: .windows)
        XCTAssertEqual(root.path, "/Users/ana/AppData/Local/IronPet")
        XCTAssertEqual(DataFolder.resolve(environment: ["LOCALAPPDATA": ""], home: home, platform: .windows), root)
    }

    func testIronPetRootWinsOnEveryPlatform() {
        for platform in [DataFolder.Platform.macOS, .windows, .other] {
            let root = DataFolder.resolve(environment: ["IRONPET_ROOT": "/tmp/test", "LOCALAPPDATA": "/data/Local"], home: home, platform: platform)
            XCTAssertEqual(root.path, "/tmp/test")
        }
    }

    func testAnEmptyIronPetRootIsIgnored() {
        XCTAssertEqual(DataFolder.resolve(environment: ["IRONPET_ROOT": ""], home: home, platform: .macOS).path, "/Users/ana/.ironpet")
    }
}
