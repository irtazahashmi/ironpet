import XCTest
@testable import IronPetCore

final class DataFolderTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/ana")

    func testMacAndOtherPlatformsUseTheDotFolderInHome() {
        for platform in [DataFolder.OS.macOS, .other] {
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
        for platform in [DataFolder.OS.macOS, .windows, .other] {
            let root = DataFolder.resolve(environment: ["IRONPET_ROOT": "/tmp/test", "LOCALAPPDATA": "/data/Local"], home: home, platform: platform)
            XCTAssertEqual(root.path, "/tmp/test")
        }
    }

    func testAnEmptyIronPetRootIsIgnored() {
        XCTAssertEqual(DataFolder.resolve(environment: ["IRONPET_ROOT": ""], home: home, platform: .macOS).path, "/Users/ana/.ironpet")
    }
}

final class PortableProgramLookupTests: XCTestCase {
    func testAbsolutePathsOfBothPlatformsAreRecognised() {
        for path in ["/usr/bin/claude", "C:\\Tools\\claude.exe", "c:/tools/claude.exe"] { XCTAssertTrue(LoginShell.isAbsolute(path), path) }
        for name in ["claude", "bin/claude", "C:claude", "C:", ""] { XCTAssertFalse(LoginShell.isAbsolute(name), name) }
    }

    func testTheShellInvocationNamesTheShellOfThePlatform() {
        let shell = ProcessSpec.shellInvocation("echo hi")
        #if os(Windows)
        XCTAssertEqual(shell.executable, "cmd.exe")
        XCTAssertEqual(shell.arguments, ["/d", "/s", "/c", "echo hi"])
        #else
        XCTAssertEqual(shell.executable, "/bin/sh")
        XCTAssertEqual(shell.arguments, ["-c", "echo hi"])
        #endif
        XCTAssertEqual(ProcessSpec.shell("echo hi").arguments, shell.arguments)
    }

    func testProcessPathFindsPathInAnyCase() {
        XCTAssertEqual(LoginShell.processPath(["Path": "C:\\a;C:\\b"]), "C:\\a;C:\\b")
        XCTAssertEqual(LoginShell.processPath(["PATH": "/a:/b", "Path": "x"]), "/a:/b")
        XCTAssertEqual(LoginShell.processPath([:]), "")
    }
}
