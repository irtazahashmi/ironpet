import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The pass the host runs at launch: with `skills.autoUpdate` on it installs and updates skills and shows one bubble, with it off it does nothing.
@MainActor
final class HostSkillsTests: XCTestCase {
    private var host: HostApp?
    private var home: URL!
    private let skillName = "ironpet-automations"
    private var before = true

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-skills-\(UUID().uuidString)").path)
        }
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-skills-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        before = ConfigStore.shared.config.skills.autoUpdate
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        ConfigStore.shared.update { $0.skills.autoUpdate = before }
        try? FileManager.default.removeItem(at: home)
    }

    private var canonical: URL { home.appendingPathComponent(".agents/skills/\(skillName)/SKILL.md") }

    private func startHost(autoUpdate: Bool) async throws -> HostApp {
        ConfigStore.shared.update { $0.skills.autoUpdate = autoUpdate }
        var settings = HostSettings(port: 0, bindAddress: "none", name: "Skills host", autoAllowPairing: true)
        settings.skillsHome = home
        let app = try HostApp(settings: settings)
        try FileManager.default.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "name: \(skillName)\nolder text".write(to: canonical, atomically: true, encoding: .utf8)
        try await app.start()
        host = app
        await app.skillsPass?.value
        return app
    }

    // S4
    func testTheLaunchPassBringsSkillsUpToDateAndShowsOneBubble() async throws {
        let app = try await startHost(autoUpdate: true)
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), BundledSkills.named(skillName)?.content)
        XCTAssertNotNil(FileManager.default.destinationOfSymbolicLinkOrNil(home.appendingPathComponent(".claude/skills/\(skillName)")))
        let bubble = try XCTUnwrap(app.bubbles.bubbles.first { $0.id == "skill-install" })
        XCTAssertEqual(bubble.title, "Skills installed")
        XCTAssertEqual(bubble.body, "Installed for Claude Code.")
    }

    // S5
    func testWithTheSwitchOffTheLaunchInstallsNothing() async throws {
        let app = try await startHost(autoUpdate: false)
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), "name: \(skillName)\nolder text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/skills").path))
        XCTAssertNil(app.bubbles.bubbles.first { $0.id == "skill-install" })
    }
}

private extension FileManager {
    func destinationOfSymbolicLinkOrNil(_ url: URL) -> String? {
        #if os(Windows)
        return fileExists(atPath: url.path) ? url.path : nil
        #else
        return try? destinationOfSymbolicLink(atPath: url.path)
        #endif
    }
}
