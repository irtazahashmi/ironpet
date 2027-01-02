import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// The Skills routes of the desktop app's Settings → General: the same states and text as the Mac's own Skills section, on a temp home.
@MainActor
final class RemoteSkillsTests: XCTestCase {
    private var home: URL!
    private var config: ConfigStore!
    private var skills: RemoteSkills!
    private let skillName = "ironpet-automations"

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-remote-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        config = ConfigStore(memory: Config())
        skills = RemoteSkills(api: APITestSupport.makeAPI(config: config), manager: SkillManager(home: home), copy: false)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func row(_ reply: [String: Any]? = nil) throws -> [String: Any] {
        let list = reply ?? skills.list()
        return try XCTUnwrap((list["skills"] as? [[String: Any]])?.first { $0["name"] as? String == skillName })
    }

    private func file(_ path: String) -> URL { home.appendingPathComponent(path).appendingPathComponent("SKILL.md") }

    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: file(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file(path), atomically: true, encoding: .utf8)
    }

    // S1
    func testInstallingASkillNamesTheAgentsItIsInstalledFor() async throws {
        XCTAssertEqual(try row()["state"] as? String, "not_installed")
        let reply = try skills.install(skillName)
        XCTAssertEqual((reply["problems"] as? [String]) ?? ["x"], [])
        let skill = try XCTUnwrap(reply["skill"] as? [String: Any])
        XCTAssertEqual(skill["state"] as? String, "installed")
        XCTAssertEqual(skill["installed_for"] as? [String], ["Claude Code", "Codex and others"])
        XCTAssertEqual(try String(contentsOf: file(".agents/skills/\(skillName)"), encoding: .utf8), BundledSkills.named(skillName)?.content)
    }

    // S2
    func testAnOlderVersionIsOutdatedUntilItIsInstalledAgain() async throws {
        try write(".agents/skills/\(skillName)", "name: \(skillName)\nolder text")
        XCTAssertEqual(try row()["state"] as? String, "outdated")
        let reply = try skills.install(skillName)
        XCTAssertEqual((reply["skill"] as? [String: Any])?["state"] as? String, "installed")
        XCTAssertEqual(try row()["state"] as? String, "installed")
    }

    // S3
    func testRemovingLeavesAForeignFolderAlone() async throws {
        _ = try skills.install(skillName)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/skills/\(skillName)"))
        try write(".claude/skills/\(skillName)", "# somebody else's skill")
        let reply = try skills.remove(skillName)
        XCTAssertEqual((reply["skill"] as? [String: Any])?["state"] as? String, "not_installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents/skills/\(skillName)").path))
        XCTAssertEqual(try String(contentsOf: file(".claude/skills/\(skillName)"), encoding: .utf8), "# somebody else's skill")
    }

    func testRemovingAnInstalledSkillClearsEveryFolder() async throws {
        _ = try skills.install(skillName)
        let reply = try skills.remove(skillName)
        XCTAssertEqual((reply["skill"] as? [String: Any])?["state"] as? String, "not_installed")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(".claude/skills/\(skillName)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents/skills/\(skillName)").path))
    }

    func testAnUnknownSkillIs404() async {
        XCTAssertThrowsError(try skills.install("nope")) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 404) }
        XCTAssertThrowsError(try skills.remove("nope")) { XCTAssertEqual(($0 as? RemoteFailure)?.code, "not_found") }
    }

    // S5
    func testTurningTheSwitchOffInstallsNothing() async throws {
        let reply = skills.setAutoUpdate(false)
        XCTAssertEqual(reply["auto_update"] as? Bool, false)
        XCTAssertFalse(config.config.skills.autoUpdate)
        XCTAssertEqual(try row(reply)["state"] as? String, "not_installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents").path))
    }

    func testTurningTheSwitchOnInstallsTheMissingSkills() async throws {
        _ = skills.setAutoUpdate(false)
        let reply = skills.setAutoUpdate(true)
        XCTAssertEqual(reply["auto_update"] as? Bool, true)
        XCTAssertEqual(try row(reply)["state"] as? String, "installed")
        XCTAssertEqual((reply["problems"] as? [String: [String]])?.isEmpty, true)
    }

    // S6
    func testAForeignFolderIsReportedAsAProblem() async throws {
        try write(".claude/skills/\(skillName)", "# somebody else's skill")
        let reply = try skills.install(skillName)
        let problems = try XCTUnwrap(reply["problems"] as? [String])
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(problems[0].hasPrefix("Claude Code: "), problems[0])
        XCTAssertTrue(problems[0].contains("is a different skill with the same name"), problems[0])
    }

    func testAnAgentFolderThatCannotBeWrittenIsReportedAsAProblem() async throws {
        // A file where the skills folder should be makes the link fail.
        try "x".write(to: home.appendingPathComponent(".claude/skills"), atomically: true, encoding: .utf8)
        let reply = try skills.install(skillName)
        let problems = try XCTUnwrap(reply["problems"] as? [String])
        XCTAssertTrue(problems.contains { $0.hasPrefix("Claude Code: ") }, "\(problems)")
    }

    // S4 helper: the pass the host runs at launch
    func testAutoInstallUpdatesWhatIsInstalledAndInstallsWhatIsMissing() async throws {
        try write(".agents/skills/\(skillName)", "name: \(skillName)\nolder text")
        let result = skills.autoInstall()
        XCTAssertTrue(result.installed.contains(skillName))
        XCTAssertEqual(result.agents, ["Claude Code"])
        XCTAssertEqual(try row()["state"] as? String, "installed")
        XCTAssertTrue(skills.autoInstall().installed.isEmpty, "nothing is left to do")
    }

    func testTheHomeRule() async {
        let root = URL(fileURLWithPath: "/tmp/ironpet-root")
        XCTAssertEqual(RemoteSkills.home(environment: ["IRONPET_SKILLS_HOME": "/tmp/x"], isolated: true, root: root).path, "/tmp/x")
        XCTAssertEqual(RemoteSkills.home(environment: [:], isolated: true, root: root).path, "/tmp/ironpet-root/skills-home")
        XCTAssertEqual(RemoteSkills.home(environment: [:], isolated: false, root: root).path, SkillInstaller.standardHome.path)
    }
}

/// S7: the routes are open to every paired phone and desktop app, and to no watch or Mac peer.
@MainActor
final class RemoteSkillsRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var home: URL!
    private var config: ConfigStore!
    private var local = "", far = "", phone = "", watch = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private let skillName = "ironpet-automations"

    override func setUp() async throws {
        TestMemory.isolate()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-skills-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config, usage: UsageStore(database: APITestSupport.memoryDatabase()))
        h.controller.server!.serveFront = true
        h.controller.server!.skills = SkillManager(home: home)
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        local = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"]).token
        let remote = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        far = remote.token
        watch = try h.addWatch()
        phone = try await h.pairDevice(name: "Phone", headers: network).token
    }

    override func tearDown() async throws {
        await h.stop()
        try? FileManager.default.removeItem(at: home)
    }

    private func call(_ method: String, _ path: String, _ token: String, _ body: [String: Any]? = nil, remote: Bool = false) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body ?? (method == "GET" || method == "DELETE" ? nil : [:]), headers: remote ? network : [:])
    }

    func testADesktopOnAnotherComputerManagesTheSkills() async throws {
        let list = try await call("GET", "/v1/settings/skills", far, remote: true)
        XCTAssertEqual(list.status, 200)
        let rows = try XCTUnwrap(list.json["skills"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, BundledSkills.all.map(\.name))
        XCTAssertEqual(list.json["auto_update"] as? Bool, true)
        let install = try await call("POST", "/v1/settings/skills/\(skillName)/install", far, remote: true)
        XCTAssertEqual(install.status, 200)
        XCTAssertEqual((install.json["skill"] as? [String: Any])?["state"] as? String, "installed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents/skills/\(skillName)/SKILL.md").path))
        let off = try await call("PUT", "/v1/settings/skills/auto-update", far, ["on": false], remote: true)
        XCTAssertEqual(off.json["auto_update"] as? Bool, false)
        XCTAssertFalse(config.config.skills.autoUpdate)
        let removed = try await call("DELETE", "/v1/settings/skills/\(skillName)", far, remote: true)
        XCTAssertEqual((removed.json["skill"] as? [String: Any])?["state"] as? String, "not_installed")
        let missing = try await call("POST", "/v1/settings/skills/nope/install", far, remote: true)
        XCTAssertEqual(missing.status, 404)
        let bad = try await call("PUT", "/v1/settings/skills/auto-update", far, ["on": "yes"], remote: true)
        XCTAssertEqual(bad.status, 400)
    }

    func testAPhoneOnAnotherComputerListsTheSkills() async throws {
        let reply = try await call("GET", "/v1/settings/skills", phone, remote: true)
        XCTAssertEqual(reply.status, 200)
    }

    func testAWatchGetsDesktopOnly() async throws {
        for (method, path) in [("GET", "/v1/settings/skills"), ("POST", "/v1/settings/skills/\(skillName)/install"),
                               ("DELETE", "/v1/settings/skills/\(skillName)"), ("PUT", "/v1/settings/skills/auto-update")] {
            let reply = try await call(method, path, watch, method == "PUT" ? ["on": true] : nil)
            XCTAssertEqual(reply.status, 403, path)
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only", path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".agents").path))
    }

    func testTheDesktopAppOnThisComputerCanAlso() async throws {
        let reply = try await call("GET", "/v1/settings/skills", local)
        XCTAssertEqual(reply.status, 200)
    }
}
