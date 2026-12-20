import XCTest
@testable import IronPetCore

/// S14: the end pause default moved, and the "Act while I talk" setting is gone. Old files load silently.
final class DesktopEndPauseConfigTests: XCTestCase {
    private func load(_ json: String) throws -> Config {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("config-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let result = Config.load(from: file)
        XCTAssertNil(result.error)
        return result.config
    }

    private func saved(_ config: Config) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try config.save(to: file)
        return try String(contentsOf: file, encoding: .utf8)
    }

    func testAnOldFileWithTheSettingAndTheOldDefaultGetsTheNewDefault() throws {
        for flag in ["true", "false"] {
            let config = try load(#"{"desktopControl": {"actWhileTalking": \#(flag), "agentEndPauseSeconds": 0.9}}"#)
            XCTAssertEqual(config.desktopControl.agentEndPauseSeconds, Config.DesktopControl.defaultAgentEndPauseSeconds, flag)
        }
    }

    func testAnOldFileWithAnotherPauseKeepsIt() throws {
        let config = try load(#"{"desktopControl": {"actWhileTalking": true, "agentEndPauseSeconds": 1.4}}"#)
        XCTAssertEqual(config.desktopControl.agentEndPauseSeconds, 1.4)
    }

    func testAFileWithoutTheSettingKeepsAPauseOfPointNine() throws {
        let config = try load(#"{"desktopControl": {"agentEndPauseSeconds": 0.9}}"#)
        XCTAssertEqual(config.desktopControl.agentEndPauseSeconds, 0.9)
    }

    func testTheNextSaveWritesNoSetting() throws {
        let config = try load(#"{"desktopControl": {"actWhileTalking": true, "agentEndPauseSeconds": 0.9}}"#)
        let text = try saved(config)
        XCTAssertFalse(text.contains("actWhileTalking"), "the key is gone from the file")
    }

    func testMigratedDropsTheKeyAndOnlyAPauseLeftAtTheOldDefault() {
        let both = Config.migrated(["desktopControl": ["actWhileTalking": true, "agentEndPauseSeconds": 0.9, "enabled": true] as [String: Any]])
        let desktop = both["desktopControl"] as? [String: Any]
        XCTAssertNil(desktop?["actWhileTalking"])
        XCTAssertNil(desktop?["agentEndPauseSeconds"])
        XCTAssertEqual(desktop?["enabled"] as? Bool, true)
        let kept = Config.migrated(["desktopControl": ["actWhileTalking": false, "agentEndPauseSeconds": 1.1] as [String: Any]])
        XCTAssertEqual((kept["desktopControl"] as? [String: Any])?["agentEndPauseSeconds"] as? Double, 1.1)
    }

    func testTheDefaultIsInsideTheStepperRange() {
        XCTAssertTrue(Config.DesktopControl.agentEndPauseRange.contains(Config.DesktopControl.defaultAgentEndPauseSeconds))
    }
}
