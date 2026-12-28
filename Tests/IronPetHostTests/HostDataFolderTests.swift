import Foundation
import XCTest
@testable import IronPetCore

/// The folder the host opens is the one the Swift app opens, so the two share `instance.lock`.
final class HostDataFolderTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/someone")

    func testWithoutIronpetRootTheFolderIsTheDotIronpetFolderOnMacAndLinux() {
        for platform in [DataFolder.OS.macOS, .other] {
            let folder = DataFolder.resolve(environment: [:], home: home, platform: platform)
            XCTAssertEqual(folder.path, "/Users/someone/.ironpet")
        }
    }

    func testIronpetRootWinsAndAnEmptyOneIsIgnored() {
        XCTAssertEqual(DataFolder.resolve(environment: ["IRONPET_ROOT": "/tmp/x"], home: home, platform: .macOS).path, "/tmp/x")
        XCTAssertEqual(DataFolder.resolve(environment: ["IRONPET_ROOT": ""], home: home, platform: .macOS).path, "/Users/someone/.ironpet")
    }
}
