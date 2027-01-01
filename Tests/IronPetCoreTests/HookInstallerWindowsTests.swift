import XCTest
@testable import IronPetCore

/// The Windows command forms and the Windows install, run on every platform through `Locations.windows`.
final class HookInstallerWindowsTests: XCTestCase {
    private var home: URL!
    private var source: URL!
    private var installer: HookInstaller!
    private var exe: URL { installer.locations.hookScript }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        source = home.appendingPathComponent("beside host/ironpet-hook.exe")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("MZ first build".utf8).write(to: source)
        installer = HookInstaller(locations: .init(
            cursorHooks: home.appendingPathComponent(".cursor/hooks.json"),
            claudeSettings: home.appendingPathComponent(".claude/settings.json"),
            hookScript: home.appendingPathComponent("AppData/Local/IronPet/bin/ironpet-hook.exe"),
            codexHooks: home.appendingPathComponent(".codex/hooks.json"),
            geminiSettings: home.appendingPathComponent(".gemini/settings.json"),
            copilotHooks: home.appendingPathComponent(".copilot/hooks/ironpet.json"),
            piExtension: home.appendingPathComponent(".pi/agent/extensions/ironpet.ts"),
            windows: true, hookSource: source))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func json(_ agent: HookInstaller.Agent) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: installer.file(for: agent))) as? [String: Any] ?? [:]
    }

    private func entries(_ agent: HookInstaller.Agent, _ event: String) throws -> [[String: Any]] {
        let hooks = try XCTUnwrap(try json(agent)["hooks"] as? [String: Any])
        let value = try XCTUnwrap(hooks[event])
        if agent == .cursor || agent == .copilot { return try XCTUnwrap(value as? [[String: Any]]) }
        return try XCTUnwrap(value as? [[String: Any]]).flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
    }

    // S4: what each agent runs.
    func testTheWindowsEntriesPerAgent() throws {
        try installer.install(HookInstaller.Agent.allCases)
        let path = HookInstaller.windowsPath(exe)
        XCTAssertFalse(path.contains("\\"))
        XCTAssertEqual(try entries(.claude, "PreToolUse").first?["command"] as? String, "\"\(path)\" claude PreToolUse")
        XCTAssertEqual(try entries(.cursor, "beforeSubmitPrompt").first?["command"] as? String, "\"\(path)\" cursor beforeSubmitPrompt")
        let codex = try XCTUnwrap(try entries(.codex, "Stop").first)
        XCTAssertEqual(codex["command"] as? String, "\"\(path)\" codex Stop")
        XCTAssertEqual(codex["commandWindows"] as? String, "\"\(path)\" codex Stop")
        let gemini = try XCTUnwrap(try entries(.gemini, "AfterAgent").first)
        XCTAssertEqual(gemini["command"] as? String, "\"\(path)\" gemini AfterAgent")
        XCTAssertNil(gemini["commandWindows"])
        let copilot = try XCTUnwrap(try entries(.copilot, "agentStop").first)
        XCTAssertEqual(copilot["powershell"] as? String, "& '\(path)' copilot agentStop")
        XCTAssertNil(copilot["bash"])
        let pi = try String(contentsOf: installer.locations.piExtension, encoding: .utf8)
        XCTAssertTrue(pi.contains("const HOOK = \"\(path)\";"), pi)
    }

    func testAPathWithASingleQuoteIsDoubledForPowerShell() throws {
        let quoted = home.appendingPathComponent("it's here/bin/IronPet/bin/ironpet-hook.exe")
        installer = HookInstaller(locations: .init(hookScript: quoted, copilotHooks: home.appendingPathComponent("copilot.json"), windows: true, hookSource: source))
        try installer.install([.copilot])
        let copilot = try XCTUnwrap(try entries(.copilot, "sessionStart").first)
        XCTAssertTrue((copilot["powershell"] as? String)?.contains("it''s here") == true, "\(copilot)")
    }

    func testWindowsPathsUseForwardSlashesWithoutALeadingSlashBeforeTheDrive() {
        XCTAssertEqual(HookInstaller.windowsPath(URL(fileURLWithPath: "/C:/Users/Ann Lee/AppData/Local/IronPet/bin/ironpet-hook.exe")),
                       "C:/Users/Ann Lee/AppData/Local/IronPet/bin/ironpet-hook.exe")
        XCTAssertEqual(HookInstaller.windowsPath(URL(fileURLWithPath: "/tmp/x/ironpet-hook.exe")), "/tmp/x/ironpet-hook.exe")
    }

    func testTheMarkerMatchesWindowsAndUnixPathsInAnyCaseAndEscaping() {
        XCTAssertTrue(HookInstaller.mentionsHook("\"C:/Users/a/AppData/Local/IronPet/bin/ironpet-hook.exe\" claude Stop"))
        XCTAssertTrue(HookInstaller.mentionsHook(#"C:\\Users\\a\\AppData\\Local\\IronPet\\bin\\ironpet-hook.exe claude Stop"#))
        XCTAssertTrue(HookInstaller.mentionsHook(#"c:\users\a\appdata\local\ironpet\bin\IRONPET-HOOK.EXE"#))
        XCTAssertTrue(HookInstaller.mentionsHook("'/Users/a/.ironpet/bin/ironpet-hook' claude Stop"))
        XCTAssertFalse(HookInstaller.mentionsHook("\"C:/tools/other-hook.exe\" claude Stop"))
    }

    func testInstallCopiesTheProgramAndCopiesItAgainOnlyWhenItChanged() throws {
        try installer.install([.claude])
        XCTAssertEqual(try Data(contentsOf: exe), Data("MZ first build".utf8))
        let first = try FileManager.default.attributesOfItem(atPath: exe.path)[.modificationDate] as? Date
        Thread.sleep(forTimeInterval: 0.05)
        try installer.install([.claude])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: exe.path)[.modificationDate] as? Date, first, "same bytes, no copy")
        try Data("MZ second build".utf8).write(to: source)
        try installer.install([.claude])
        XCTAssertEqual(try Data(contentsOf: exe), Data("MZ second build".utf8))
    }

    func testInstallWithoutAProgramFailsUnlessAnOlderCopyIsThere() throws {
        try FileManager.default.removeItem(at: source)
        XCTAssertThrowsError(try installer.install([.claude]))
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: exe)
        XCTAssertNoThrow(try installer.install([.claude]))
        XCTAssertEqual(try Data(contentsOf: exe), Data("old".utf8))
    }

    // S6: turning hooks off leaves no entry that points at the exe, and other tools' entries stay.
    func testUninstallLeavesNoEntryOfOursAndKeepsOtherTools() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        try #"{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"\"C:/tools/other.exe\" stop"}]}]}}"#
            .write(to: installer.locations.claudeSettings, atomically: true, encoding: .utf8)
        try #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"other","commandWindows":"other.cmd"}]}]}}"#
            .write(to: installer.locations.codexHooks, atomically: true, encoding: .utf8)
        try #"{"version":1,"hooks":{"stop":[{"command":"\"C:/tools/cursor-other.exe\""}]}}"#
            .write(to: installer.locations.cursorHooks, atomically: true, encoding: .utf8)
        try installer.install(HookInstaller.Agent.allCases)
        for agent in HookInstaller.Agent.allCases { XCTAssertTrue(installer.isInstalled(agent), agent.rawValue) }
        try installer.uninstall()
        for agent in HookInstaller.Agent.allCases {
            XCTAssertFalse(installer.isInstalled(agent), agent.rawValue)
            if FileManager.default.fileExists(atPath: installer.file(for: agent).path) {
                let text = try String(contentsOf: installer.file(for: agent), encoding: .utf8)
                XCTAssertFalse(text.lowercased().contains("ironpet-hook"), "\(agent.rawValue): \(text)")
            }
        }
        let claude = try json(.claude)
        XCTAssertEqual(claude["model"] as? String, "opus")
        XCTAssertEqual(try entries(.claude, "Stop").first?["command"] as? String, "\"C:/tools/other.exe\" stop")
        XCTAssertEqual(try entries(.codex, "Stop").first?["commandWindows"] as? String, "other.cmd")
        XCTAssertEqual(try entries(.cursor, "stop").first?["command"] as? String, "\"C:/tools/cursor-other.exe\"")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.locations.copilotHooks.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.locations.piExtension.path))
    }

    func testReinstallIsANoOp() throws {
        try installer.install([.cursor, .claude, .codex, .copilot])
        XCTAssertEqual(try installer.install([.cursor, .claude, .codex, .copilot]), [])
    }

    func testConfigFilesShowWithTheHomeFolderShortenedOnWindowsSlashesOrNot() {
        XCTAssertEqual(HookInstaller.displayPath("C:/Users/Ann/.codex/hooks.json", home: #"C:\Users\Ann"#, windows: true), "~/.codex/hooks.json")
        XCTAssertEqual(HookInstaller.displayPath("/c:/users/ann/.codex/hooks.json", home: "C:/Users/Ann", windows: true), "~/.codex/hooks.json")
        XCTAssertEqual(HookInstaller.displayPath("D:/other/hooks.json", home: "C:/Users/Ann", windows: true), "D:/other/hooks.json")
        XCTAssertEqual(HookInstaller.displayPath("/Users/ann/.codex/hooks.json", home: "/Users/ann", windows: false), "~/.codex/hooks.json")
    }

    func testTheProgramIsFoundBesideTheHostOrByTheVariable() throws {
        let folder = home.appendingPathComponent("host")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(HookInstaller.bundledProgram(environment: [:], executableFolder: folder))
        let beside = folder.appendingPathComponent(HookInstaller.programName)
        try Data("MZ".utf8).write(to: beside)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: beside.path)
        XCTAssertEqual(HookInstaller.bundledProgram(environment: [:], executableFolder: folder)?.path, beside.path)
        XCTAssertNil(HookInstaller.bundledProgram(environment: ["IRONPET_HOOK_EXE": home.appendingPathComponent("missing.exe").path], executableFolder: folder))
        XCTAssertEqual(HookInstaller.bundledProgram(environment: ["IRONPET_HOOK_EXE": beside.path], executableFolder: nil)?.path, beside.path)
    }
}
