import Foundation
import XCTest
@testable import IronPetHostKit

/// The server's release version, which the desktop app compares with its own. Linux and Windows have no bundle, so the package
/// writes `IronPetHost.version` next to `IronPetHost`.
final class HostReleaseVersionTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ text: String) throws {
        try text.write(to: folder.appendingPathComponent(HostApp.versionFileName), atomically: true, encoding: .utf8)
    }

    /// A bundle with no version keys, like the test runner's or a plain folder.
    private var bare: Bundle { Bundle(for: HostReleaseVersionTests.self) }

    func testTheVersionFileGivesTheVersionAndTheBuild() throws {
        try XCTSkipIf(bare.object(forInfoDictionaryKey: "CFBundleShortVersionString") != nil, "the test bundle has a version of its own")
        try write("0.1.16\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "0.1.16")
        XCTAssertEqual(HostApp.releaseBuild(bundle: bare, executableFolder: folder), "dev")
        try write("0.1.16+42\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "0.1.16")
        XCTAssertEqual(HostApp.releaseBuild(bundle: bare, executableFolder: folder), "42")
        try write("0.2.0-beta.1\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "0.2.0-beta.1")
    }

    func testNoFileAndNoBundleVersionIsDev() throws {
        try XCTSkipIf(bare.object(forInfoDictionaryKey: "CFBundleShortVersionString") != nil, "the test bundle has a version of its own")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "dev")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: nil), "dev")
        try write("\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "dev", "an empty file is no version")
        try write("+7\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bare, executableFolder: folder), "dev", "a build with no version is no version")
        XCTAssertEqual(HostApp.releaseBuild(bundle: bare, executableFolder: folder), "dev")
    }

    func testTheMarkerRecordsTheVersionTheServerAnswers() {
        let executableFolder = Bundle.main.executableURL?.deletingLastPathComponent()
        XCTAssertEqual(HostTakeover.Environment.live.version, HostApp.releaseVersion(bundle: .main, executableFolder: executableFolder))
    }

    #if os(macOS)
    func testTheBundleVersionWinsOverTheFile() throws {
        let app = folder.appendingPathComponent("Test.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "test.release.version", "CFBundleShortVersionString": "3.4.5", "CFBundleVersion": "99"]
        try (plist as NSDictionary).write(to: app.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: folder.appendingPathComponent("Test.app")))
        try write("0.1.16+42\n")
        XCTAssertEqual(HostApp.releaseVersion(bundle: bundle, executableFolder: folder), "3.4.5")
        XCTAssertEqual(HostApp.releaseBuild(bundle: bundle, executableFolder: folder), "99")
    }
    #endif
}
