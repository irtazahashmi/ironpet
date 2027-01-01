import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The coding agents' hooks reach the host: the hook script posts to the agent listener, the sessions show up in the API, the CLI
/// subcommands answer from the host, the host installs the hooks, and a click focuses a session's window. Every folder is made up.
@MainActor
final class HostHooksTests: XCTestCase {
    private var host: HostApp?
    private var scratch: URL!

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-hooks-\(UUID().uuidString)").path)
        }
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        ConfigStore.shared.update { $0.integrations = Config.Integrations() }
        try? FileManager.default.removeItem(at: scratch)
    }

    private func locations(in home: URL) -> HookInstaller.Locations {
        HookInstaller.Locations(
            cursorHooks: home.appendingPathComponent(".cursor/hooks.json"), claudeSettings: home.appendingPathComponent(".claude/settings.json"),
            hookScript: home.appendingPathComponent(".ironpet/bin/ironpet-hook"), codexHooks: home.appendingPathComponent(".codex/hooks.json"),
            geminiSettings: home.appendingPathComponent(".gemini/settings.json"), copilotHooks: home.appendingPathComponent(".copilot/hooks/ironpet.json"),
            piExtension: home.appendingPathComponent(".pi/agent/extensions/ironpet.ts"))
    }

    private func startHost(hooksIn home: URL? = nil, locations explicit: HookInstaller.Locations? = nil) async throws -> HostApp {
        var settings = HostSettings(port: 0, bindAddress: "none", name: "Hooks host", autoAllowPairing: true)
        settings.hookLocations = explicit ?? home.map(locations(in:)) ?? locations(in: scratch.appendingPathComponent("unused-home"))
        let app = try HostApp(settings: settings)
        try await app.start()
        host = app
        return app
    }

    private func waitForSession(_ id: String, status: AgentStatus, in app: HostApp) async throws -> AgentSession? {
        for _ in 0..<150 {
            if let session = app.api.agents.list().first(where: { $0.id == id }), session.status == status { return session }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return app.api.agents.list().first { $0.id == id }
    }

    #if !os(Windows)
    /// Runs the hook script the way an agent does: the payload on stdin, the source and event as arguments, `IRONPET_ROOT` naming the folder.
    private func runHook(_ source: String, _ event: String, payload: [String: Any], environment: [String: String] = [:]) throws {
        let script = scratch.appendingPathComponent("ironpet-hook")
        if !FileManager.default.fileExists(atPath: script.path) {
            try Data(HookScript.contents.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        let process = Process()
        process.executableURL = script
        process.arguments = [source, event]
        process.environment = ProcessInfo.processInfo.environment.merging(["IRONPET_ROOT": Paths.root.path], uniquingKeysWith: { $1 }).merging(environment, uniquingKeysWith: { $1 })
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "the hook script always exits 0")
    }

    // MARK: S1

    func testTheHookScriptMakesASessionRunningAndStopMakesItDone() async throws {
        let app = try await startHost()
        let id = "claude:s-\(UUID().uuidString.prefix(8))"
        let session = String(id.dropFirst("claude:".count))
        try await Task.detached { [self] in
            try await runHook("claude", "PreToolUse", payload: ["session_id": session, "cwd": "/tmp/made-up-project", "tool_name": "Bash"],
                              environment: ["ITERM_SESSION_ID": "w0t0p0:ABCD-1234"])
        }.value
        let running = try await waitForSession(id, status: .running, in: app)
        XCTAssertEqual(running?.status, .running)
        XCTAssertEqual(running?.origin.workspace, "/tmp/made-up-project")
        XCTAssertEqual(running?.origin.itermSessionID, "w0t0p0:ABCD-1234")
        XCTAssertEqual(running?.detail, "Bash")

        try await Task.detached { [self] in
            try await runHook("claude", "Stop", payload: ["session_id": session, "cwd": "/tmp/made-up-project", "last_assistant_message": "Done."])
        }.value
        let done = try await waitForSession(id, status: .done, in: app)
        XCTAssertEqual(done?.status, .done)
    }

    func testTheListenerRefusesAnEventWithoutTheTokenAndTrackingOffDropsIt() async throws {
        let app = try await startHost()
        let port = try XCTUnwrap(Int(try String(contentsOf: Paths.portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        func post(token: String?, event: String? = "PreToolUse", session: String) async throws -> Int {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/event")))
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["session_id": session])
            if let token { request.setValue(token, forHTTPHeaderField: "x-ironpet-token") }
            request.setValue("claude", forHTTPHeaderField: "x-ironpet-source")
            if let event { request.setValue(event, forHTTPHeaderField: "x-ironpet-event") }
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        let token = try String(contentsOf: Paths.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let refused = try await post(token: nil, session: "no-token")
        XCTAssertEqual(refused, 401)
        let malformed = try await post(token: token, event: nil, session: "no-event")
        XCTAssertEqual(malformed, 400)
        XCTAssertTrue(app.api.agents.list().filter { $0.id.hasSuffix("no-token") || $0.id.hasSuffix("no-event") }.isEmpty)

        ConfigStore.shared.update { $0.integrations.trackAgents = false }
        let accepted = try await post(token: token, session: "tracking-off")
        XCTAssertEqual(accepted, 204, "the hook still gets its answer")
        XCTAssertTrue(app.api.agents.list().filter { $0.id.hasSuffix("tracking-off") }.isEmpty, "with tracking off the event is ignored")
    }
    #endif

    #if os(Windows)
    /// S4 on Windows: the host installs the hooks and copies `ironpet-hook.exe`, and the copy that the agents' config names reports to the
    /// host's listener. `IRONPET_HOOK_EXE` names the built program, so the test is skipped where nothing built it.
    func testTheInstalledHookProgramMakesASessionRunningAndStopMakesItDone() async throws {
        guard let built = ProcessInfo.processInfo.environment["IRONPET_HOOK_EXE"], !built.isEmpty else {
            throw XCTSkip("IRONPET_HOOK_EXE names the built ironpet-hook.exe")
        }
        ConfigStore.shared.update { $0.integrations.claudeHooks = true }
        let home = scratch.appendingPathComponent("home-exe")
        var wanted = locations(in: home)
        wanted.hookScript = home.appendingPathComponent("IronPet/bin/ironpet-hook.exe")
        wanted.hookSource = URL(fileURLWithPath: built)
        let app = try await startHost(locations: wanted)
        let installer = HookInstaller(locations: wanted)
        XCTAssertTrue(installer.isInstalled(.claude), "the host installed the Claude Code hook")
        XCTAssertEqual(try Data(contentsOf: wanted.hookScript), try Data(contentsOf: wanted.hookSource!), "the program was copied")

        let session = "s-\(UUID().uuidString.prefix(8))"
        func run(_ event: String, _ payload: [String: Any]) async throws {
            try await Task.detached {
                let process = Process()
                process.executableURL = wanted.hookScript
                process.arguments = ["claude", event]
                process.environment = ProcessInfo.processInfo.environment.merging(["IRONPET_ROOT": Paths.root.path], uniquingKeysWith: { $1 })
                let input = Pipe()
                process.standardInput = input
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let started = Date()
                try process.run()
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0, "the hook always exits 0")
                XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "the hook ends within its 1 s limit")
            }.value
        }
        try await run("PreToolUse", ["session_id": session, "cwd": "C:/made-up-project", "tool_name": "Bash"])
        let running = try await waitForSession("claude:\(session)", status: .running, in: app)
        XCTAssertEqual(running?.status, .running)
        XCTAssertEqual(running?.detail, "Bash")
        try await run("Stop", ["session_id": session, "cwd": "C:/made-up-project", "last_assistant_message": "Done."])
        let done = try await waitForSession("claude:\(session)", status: .done, in: app)
        XCTAssertEqual(done?.status, .done)
    }
    #endif

    // MARK: S2

    func testTheCLIAnswersFromTheHost() async throws {
        let app = try await startHost()
        let name = "Hooks CLI \(UUID().uuidString.prefix(6))"
        _ = app
        // `AutomationCLI` blocks its thread until the host answers, so it runs off the main actor the host needs.
        let added = await Task.detached { AutomationCLI.execute(["add", "--name", name, "--every", "60", "--title", "T", "--body", "B"]) }.value
        XCTAssertEqual(added.code, 0, added.err)
        let list = await Task.detached { AutomationCLI.execute(["list"]) }.value
        XCTAssertEqual(list.code, 0, list.err)
        XCTAssertTrue(list.out.contains(name), list.out)
    }

    // MARK: S3

    #if !os(Windows)
    private func contents(of home: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        // The enumerator reports the resolved path (`/private/var`), the installer the one it was given.
        let resolved = home.resolvingSymlinksInPath().path
        let enumerator = FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            // The files name the hook script by its full path, which differs between the two folders.
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
                .replacingOccurrences(of: home.path, with: "HOME").replacingOccurrences(of: resolved, with: "HOME")
            found[String(url.resolvingSymlinksInPath().path.dropFirst(resolved.count))] = Data(text.utf8)
        }
        return found
    }

    func testTheHostInstallsTheHooksAsTheMacAppDoesAndASecondStartChangesNothing() async throws {
        ConfigStore.shared.update { $0.integrations.claudeHooks = true; $0.integrations.setWatches(true, .codex) }
        let expected = scratch.appendingPathComponent("expected")
        try HookInstaller(locations: locations(in: expected)).install([.claude, .codex])
        let wanted = try contents(of: expected)
        XCTAssertFalse(wanted.isEmpty)

        let home = scratch.appendingPathComponent("home")
        _ = try await startHost(hooksIn: home)
        let first = try contents(of: home)
        XCTAssertEqual(first, wanted)
        let modified = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(".claude/settings.json").path)[.modificationDate] as? Date

        await host?.stop()
        host = nil
        _ = try await startHost(hooksIn: home)
        XCTAssertEqual(try contents(of: home), first)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(".claude/settings.json").path)[.modificationDate] as? Date, modified,
                       "a second start rewrites nothing")
    }

    func testTurningTrackingOffTakesTheHooksOut() async throws {
        ConfigStore.shared.update { $0.integrations.claudeHooks = true }
        let home = scratch.appendingPathComponent("home-off")
        _ = try await startHost(hooksIn: home)
        let installer = HookInstaller(locations: locations(in: home))
        XCTAssertTrue(installer.isInstalled(.claude))
        ConfigStore.shared.update { $0.integrations.trackAgents = false }
        for _ in 0..<100 where installer.isInstalled(.claude) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(installer.isInstalled(.claude))
    }

    /// The route type the desktop app's settings call, with the agents found on this computer made up.
    private func sessionRoute(_ app: HostApp) -> RemoteSessionSettings {
        RemoteSessionSettings(api: app.api, found: { [.claude, .codex] })
    }

    func testWatchingAnAgentInstallsItsHooksAndItsSessionsShowUp() async throws {
        let home = scratch.appendingPathComponent("home-watch")
        let app = try await startHost(hooksIn: home)
        let installer = HookInstaller(locations: locations(in: home))
        ConfigStore.shared.update { $0.integrations.setTracking(true, found: []) }
        XCTAssertFalse(installer.isInstalled(.codex))
        _ = try sessionRoute(app).put(["watch": ["id": "codex", "on": true]])
        for _ in 0..<100 where !installer.isInstalled(.codex) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(installer.isInstalled(.codex))
        let key = "codex-\(UUID().uuidString.prefix(8))"
        app.api.agents.ingest(HookEvent(source: .codex, name: "PreToolUse", payload: ["session_id": key, "tool_name": "Bash"],
                                        origin: SessionOrigin(workspace: "/tmp/made-up-project")),
                              trackAgents: app.api.settings.config.integrations.trackAgents)
        XCTAssertTrue(app.api.agents.sessions.contains { $0.source == .codex })
    }

    func testTurningOneAgentOffTakesOutOnlyItsHooks() async throws {
        let home = scratch.appendingPathComponent("home-one-off")
        ConfigStore.shared.update { $0.integrations.setTracking(true, found: []); $0.integrations.claudeHooks = true; $0.integrations.setWatches(true, .codex) }
        let app = try await startHost(hooksIn: home)
        let installer = HookInstaller(locations: locations(in: home))
        XCTAssertTrue(installer.isInstalled(.claude))
        XCTAssertTrue(installer.isInstalled(.codex))
        let answer = try sessionRoute(app).put(["watch": ["id": "codex", "on": false]])
        for _ in 0..<100 where installer.isInstalled(.codex) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(installer.isInstalled(.codex))
        XCTAssertTrue(installer.isInstalled(.claude))
        XCTAssertEqual(answer["track_agents"] as? Bool, true)
        XCTAssertTrue(app.api.settings.config.integrations.claudeHooks)
    }
    #endif

    // MARK: S4

    private func session(_ edit: (inout SessionOrigin) -> Void) -> AgentSession {
        var s = AgentSession(id: "claude:c1", source: .claude)
        s.origin.workspace = "/tmp/made-up-project"
        edit(&s.origin)
        return s
    }

    func testFocusRunsTheSameAppleScriptAsTheMacApp() async {
        #if os(macOS)
        var focused: [String] = [], raised = 0
        let effects = SourceJumper.Effects(openURL: { _ in false }, run: { _, _ in false }, activate: { _, _ in }, findExecutable: { _, _ in nil },
                                           focusITerm: { focused.append($0); return true }, raiseITerm: { raised += 1 })
        HostWindows.focus(session { $0.itermSessionID = "w0t1p0:9A8B7C6D-0000-1111-2222-333344445555"; $0.ownerBundleID = nil },
                          config: Config(), effects: effects, isInstalled: { _ in false })
        XCTAssertEqual(focused, ["w0t1p0:9A8B7C6D-0000-1111-2222-333344445555"])
        XCTAssertEqual(raised, 1)
        XCTAssertTrue(SourceJumper.itermScript(focused[0]).contains(#"if id of s is "9A8B7C6D-0000-1111-2222-333344445555" then"#))
        #endif
    }

    func testTheAppChosenInSettingsIsTheOneAFocusOpens() async throws {
        #if os(macOS)
        let app = try await startHost()
        _ = try RemoteSessionSettings(api: app.api, found: { [] }).put(["open_in": "dev.zed.Zed"])
        XCTAssertEqual(app.api.settings.config.openIn, "dev.zed.Zed")
        var opened: [String] = []
        let effects = SourceJumper.Effects(openURL: { opened.append($0.absoluteString); return true }, run: { _, _ in false },
                                           activate: { _, _ in }, findExecutable: { _, _ in nil }, focusITerm: { _ in false }, raiseITerm: {})
        HostWindows.focus(session { _ in }, config: app.api.settings.config, effects: effects, isInstalled: { _ in true })
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened.first?.hasPrefix("zed://file/") == true, "\(opened)")
        #endif
    }

    func testFocusAnswersUnavailableWhereTheHostCannotOpenAWindow() async throws {
        let app = try await startHost()
        let id = "claude:focus-\(UUID().uuidString.prefix(6))"
        app.api.agents.focusHandler = nil
        app.api.agents.ingest(HookEvent(source: .claude, name: "PreToolUse", payload: ["session_id": String(id.dropFirst(7))],
                                        origin: SessionOrigin()), trackAgents: true)
        XCTAssertThrowsError(try app.api.agents.focus(id)) { XCTAssertEqual(($0 as? APIError)?.code, .unavailable) }
    }

    func testOnlyTheDesktopAppOnThisComputerMayFocusASession() async throws {
        let app = try await startHost()
        let key = "focus-\(UUID().uuidString.prefix(6))"
        let id = "claude:\(key)"
        app.api.agents.ingest(HookEvent(source: .claude, name: "PreToolUse", payload: ["session_id": key], origin: SessionOrigin(workspace: "/tmp/x")),
                              trackAgents: true)
        var focused: [String] = []
        app.api.agents.focusHandler = { focused.append($0.id) }
        let port = try XCTUnwrap(app.server.port)

        func focus(as kind: SyncPeerKind) async throws -> Int {
            let link = try XCTUnwrap(app.pairingLink())
            let paired = try await PairingFlow(link: link, deviceName: "Focus \(UUID().uuidString.prefix(6))", nodeID: kind == .windows ? nil : "node_\(UUID().uuidString.prefix(6))",
                                               kind: kind, pollInterval: .milliseconds(50)).run()
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/agents/\(id)/focus")))
            request.httpMethod = "POST"
            request.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        let desktop = try await focus(as: .windows)
        XCTAssertEqual(desktop, 200)
        XCTAssertEqual(focused, [id])
        let phone = try await focus(as: .phone)
        XCTAssertEqual(phone, 403)
        XCTAssertEqual(focused, [id], "a phone moves no window")
    }

    func testThePetShowsARunningSessionAndAQuestionWithABadge() async throws {
        let app = try await startHost()
        func send(_ name: String, _ key: String) {
            app.api.agents.ingest(HookEvent(source: .claude, name: name, payload: ["session_id": key, "tool_name": "Bash"], origin: SessionOrigin()), trackAgents: true)
        }
        XCTAssertEqual(app.api.pet.state(), PetState(mood: "idle", badge: 0))
        send("PreToolUse", "pet-a")
        XCTAssertEqual(app.api.pet.state(), PetState(mood: "working", badge: 1))
        send("PermissionRequest", "pet-b")
        XCTAssertEqual(app.api.pet.state(), PetState(mood: "needsInput", badge: 1))
    }
}
