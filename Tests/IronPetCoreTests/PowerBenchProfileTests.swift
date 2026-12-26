import XCTest
@testable import IronPetCore

/// `scripts/power_bench.py` writes each profile's `config` object as the config.json of a temporary data folder. These tests load
/// the same files with the app's own loader, so a renamed key fails here and not in the middle of a ten minute run.
#if !os(Windows)
final class PowerBenchProfileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("power-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private struct Profile {
        let name: String
        let config: [String: Any]
        let builtIn: Bool
        let withHistory: Int
    }

    private func profiles() throws -> [String: Profile] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/power_bench")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        var found: [String: Profile] = [:]
        for file in files {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let automations = try XCTUnwrap(object["automations"] as? [String: Any])
            let name = try XCTUnwrap(object["name"] as? String)
            XCTAssertEqual(file.deletingPathExtension().lastPathComponent, name)
            found[name] = Profile(name: name, config: try XCTUnwrap(object["config"] as? [String: Any]),
                                  builtIn: automations["builtIn"] as? Bool ?? false, withHistory: automations["withHistory"] as? Int ?? 0)
        }
        return found
    }

    /// What the script writes, read back through `Config.load`.
    private func loaded(_ profile: Profile) throws -> Config {
        let file = directory.appendingPathComponent("\(profile.name).json")
        try JSONSerialization.data(withJSONObject: profile.config).write(to: file)
        let result = Config.load(from: file)
        XCTAssertNil(result.error, "\(profile.name): \(result.error ?? "")")
        return result.config
    }

    func testEveryProfileLoadsWithoutError() throws {
        let all = try profiles()
        XCTAssertEqual(Set(all.keys), ["idle-default", "idle-all-on", "no-wake-word", "no-capture", "no-desktop-control", "no-automations", "automations-40"])
        for profile in all.values { _ = try loaded(profile) }
    }

    func testDefaultProfileSetsNothing() throws {
        let profile = try XCTUnwrap(profiles()["idle-default"])
        XCTAssertTrue(profile.config.isEmpty)
        XCTAssertFalse(profile.builtIn)
        XCTAssertEqual(try loaded(profile), Config.load(from: directory.appendingPathComponent("missing.json")).config)
    }

    func testAllOnTurnsEveryFeatureOn() throws {
        let c = try loaded(try XCTUnwrap(profiles()["idle-all-on"]))
        XCTAssertTrue(c.screenCapture.enabled)
        XCTAssertTrue(c.desktopControl.enabled)
        XCTAssertNotNil(c.voiceWakeName, "the pet's wake word needs voice notes and its own switch")
        XCTAssertNotNil(c.desktopWakeName, "the companion's wake word needs desktop control, voice notes and its own switch")
        XCTAssertTrue(try XCTUnwrap(profiles()["idle-all-on"]).builtIn)
    }

    func testEachSuspectProfileTurnsOffExactlyOneFeature() throws {
        let all = try profiles()
        let on = try loaded(try XCTUnwrap(all["idle-all-on"]))

        let noWake = try loaded(try XCTUnwrap(all["no-wake-word"]))
        XCTAssertNil(noWake.voiceWakeName)
        XCTAssertNil(noWake.desktopWakeName)
        XCTAssertEqual(noWake.screenCapture, on.screenCapture)
        XCTAssertEqual(noWake.desktopControl.enabled, true)

        let noCapture = try loaded(try XCTUnwrap(all["no-capture"]))
        XCTAssertFalse(noCapture.screenCapture.enabled)
        XCTAssertEqual(noCapture.voiceWakeName, on.voiceWakeName)
        XCTAssertEqual(noCapture.desktopWakeName, on.desktopWakeName)

        let noDesktop = try loaded(try XCTUnwrap(all["no-desktop-control"]))
        XCTAssertFalse(noDesktop.desktopControl.enabled)
        XCTAssertNil(noDesktop.desktopWakeName)
        XCTAssertNotNil(noDesktop.voiceWakeName)
        XCTAssertTrue(noDesktop.screenCapture.enabled)

        let noAutomations = try XCTUnwrap(all["no-automations"])
        XCTAssertEqual(try loaded(noAutomations), on)
        XCTAssertFalse(noAutomations.builtIn)
        XCTAssertEqual(noAutomations.withHistory, 0)

        let forty = try XCTUnwrap(all["automations-40"])
        XCTAssertEqual(try loaded(forty), on)
        XCTAssertEqual(forty.withHistory, 40)
    }
}
#endif
