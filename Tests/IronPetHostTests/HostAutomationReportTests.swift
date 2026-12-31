import Foundation
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// What the headless host does with an automation's result: a notice in the main chat for `report: chat`, silence for a `quiet` output,
/// and a session of its own for a `session: new` prompt. The host starts on a fake spawner that records every process, with the stub
/// agent installed as `cursor-agent`, so no real agent starts and no quota is spent.
@MainActor
final class HostAutomationReportTests: XCTestCase {
    private final class RecordingSpawner: ProcessSpawner, @unchecked Sendable {
        private let lock = NSLock()
        private var specs: [ProcessSpec] = []
        private let inner = POSIXProcessSpawner()
        var recorded: [ProcessSpec] { lock.withLock { specs } }

        func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
            lock.withLock { specs.append(spec) }
            return try inner.spawn(spec)
        }

        func shell(command: String, environment: [String: String]?) throws -> RunningProcess {
            try inner.shell(command: command, environment: environment)
        }
    }

    private static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-autoreport-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setEnvironment("IRONPET_ROOT", folder.appendingPathComponent("data").path) }
        return folder
    }()

    private var host: HostApp?
    private var spawner = RecordingSpawner()
    private var savedConfig: Config?
    private var answerFile: URL { Self.folder.appendingPathComponent("answer.txt") }
    private var requestLog: URL { Self.folder.appendingPathComponent("requests.log") }

    override func setUp() async throws {
        let bin = Self.folder.appendingPathComponent("bin")
        #if os(Windows)
        let name = "cursor-agent.exe", stubName = "IronPetStubAgent.exe"
        #else
        let name = "cursor-agent", stubName = "IronPetStubAgent"
        #endif
        let beside = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let candidates = [beside, beside.appendingPathComponent("debug"), beside.appendingPathComponent("release")].map { $0.appendingPathComponent(stubName) }
        let stub = try XCTUnwrap(candidates.first { FileManager.default.fileExists(atPath: $0.path) }, "build IronPetStubAgent first: \(candidates.map(\.path))")
        let target = bin.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: stub, to: target) }
        setEnvironment("IRONPET_LOGIN_PATH", bin.path + String(LoginShell.pathSeparator) + LoginShell.processPath())
        setEnvironment("IRONPET_STUB_ANSWER_FILE", answerFile.path)
        setEnvironment("IRONPET_STUB_REQUEST_LOG", requestLog.path)
        setEnvironment("IRONPET_STUB_MODELS", "stub-default,retro-model")
        try? FileManager.default.removeItem(at: requestLog)
        spawner = RecordingSpawner()
        savedConfig = ConfigStore.shared.config
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        if let savedConfig { ConfigStore.shared.update { $0 = savedConfig } }
        setEnvironment("IRONPET_STUB_ANSWER_FILE", "")
        setEnvironment("IRONPET_STUB_REQUEST_LOG", "")
        setEnvironment("IRONPET_STUB_MODELS", "")
    }

    private func startHost() async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Automation host", autoAllowPairing: true), spawner: spawner)
        try await app.start()
        app.hostJobs.stop()
        _ = try app.registry.update(AgentRegistry.chatAgentID, AgentRecordPatch(agentCli: "cursor"))
        app.api.chat.chatSession.attach(registry: app.registry)
        host = app
        return app
    }

    private func wait(seconds: Double = 30, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 25_000_000) }
    }

    /// The system notices in the main chat that came from this automation.
    private func notices(_ app: HostApp, _ id: String) -> [String] {
        (app.api.chats.session(for: nil)?.items ?? []).compactMap { item in
            guard case .notice(let text) = item.kind, item.meta?.contains(where: { $0.source == "automation:\(id)" }) == true else { return nil }
            return text
        }
    }

    private func add(_ app: HostApp, _ automation: Automation) throws {
        try app.automationService.store.replace(app.automationService.store.automations + [automation], agent: .default)
    }

    private func shell(_ id: String, command: String, report: String?, quiet: Automation.QuietReplies? = nil) -> Automation {
        Automation(id: id, name: "Sync \(id)", trigger: .init(type: "interval", minutes: 15, clock: "wall"),
                   action: .init(type: "shell", command: command, quiet: quiet, report: report), createdBy: "user")
    }

    private func history(_ app: HostApp, _ id: String) -> String? { app.automationService.history(id, limit: 1).first?["output"] }

    // S8 and S9

    func testAShellAutomationThatReportsToChatPostsOneNoticeAndNoBubble() async throws {
        let app = try await startHost()
        let before = Set(app.bubbles.bubbles.map(\.id))
        try add(app, shell("loud", command: "echo 3 skills synced", report: "chat"))
        _ = await app.automationService.call("run_now", ["id": "loud"], by: "user")
        await wait { !notices(app, "loud").isEmpty }
        XCTAssertEqual(notices(app, "loud").count, 1)
        XCTAssertTrue(notices(app, "loud")[0].contains("Sync loud"), notices(app, "loud")[0])
        // The notice starts a chat turn, whose end raises the chat's own bubble. The automation's bubble is the one named for it.
        let fresh = Set(app.bubbles.bubbles.map(\.id)).subtracting(before)
        XCTAssertFalse(fresh.contains { $0.contains("loud") }, "no Waiting for you bubble: \(fresh)")
    }

    func testAQuietShellOutputPostsNothingAndShowsNoBubble() async throws {
        let app = try await startHost()
        let before = Set(app.bubbles.bubbles.map(\.id))
        try add(app, shell("quiet", command: "echo ok", report: "chat", quiet: "ok"))
        try add(app, shell("quiet-bubble", command: "echo ok", report: nil, quiet: "ok"))
        _ = await app.automationService.call("run_now", ["id": "quiet"], by: "user")
        _ = await app.automationService.call("run_now", ["id": "quiet-bubble"], by: "user")
        await wait { history(app, "quiet") != nil && history(app, "quiet-bubble") != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(history(app, "quiet"), "no changes")
        XCTAssertEqual(history(app, "quiet-bubble"), "no changes", "finish checks quiet too")
        XCTAssertTrue(notices(app, "quiet").isEmpty)
        XCTAssertEqual(Set(app.bubbles.bubbles.map(\.id)).subtracting(before), [], "no bubble")
    }

    // S10

    private func prompt(_ id: String, quiet: Automation.QuietReplies? = nil, report: String? = "chat") -> Automation {
        Automation(id: id, name: "Retro \(id)", trigger: .init(type: "interval", minutes: 60, clock: "wall"),
                   action: .init(type: "prompt", prompt: "Write the \(id) retro", agent: "cursor", model: "retro-model", quiet: quiet, session: "new", report: report,
                                 allowedTools: ["Bash(git log:*)"]), createdBy: "user")
    }

    func testANewSessionPromptRunsOnTheAutomationsAgentAndModelAndReportsOnce() async throws {
        try "The week had 4 merges.".write(to: answerFile, atomically: true, encoding: .utf8)
        let app = try await startHost()
        try add(app, prompt("daily"))
        _ = await app.automationService.call("run_now", ["id": "daily"], by: "user")
        await wait { !notices(app, "daily").isEmpty }
        XCTAssertEqual(notices(app, "daily").count, 1, "history: \(history(app, "daily") ?? "none")")
        XCTAssertTrue(notices(app, "daily")[0].contains("The week had 4 merges."))
        XCTAssertNotEqual(history(app, "daily"), "no agent")
        let started = spawner.recorded.filter { let name = $0.executable.lowercased(); return name.hasSuffix("cursor-agent") || name.hasSuffix("cursor-agent.exe") }
        XCTAssertFalse(started.isEmpty, "the run starts the automation's agent through the host's spawner: \(spawner.recorded.map(\.executable))")
        // The agent is told the model and the allowed tools over the protocol, not on its command line.
        let requests = (try? String(contentsOf: requestLog, encoding: .utf8)) ?? ""
        XCTAssertTrue(requests.contains("session/set_model") && requests.contains("retro-model"), "the model reaches the agent: \(requests)")
        XCTAssertTrue(requests.contains("Bash(git log:*)"), "the allowed tools reach the agent: \(requests)")
    }

    func testAQuietNewSessionAnswerPostsNothing() async throws {
        try "nothing new".write(to: answerFile, atomically: true, encoding: .utf8)
        let app = try await startHost()
        let before = Set(app.bubbles.bubbles.map(\.id))
        try add(app, prompt("quiet-prompt", quiet: "nothing new"))
        _ = await app.automationService.call("run_now", ["id": "quiet-prompt"], by: "user")
        await wait { history(app, "quiet-prompt") != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(history(app, "quiet-prompt"), "no changes")
        XCTAssertTrue(notices(app, "quiet-prompt").isEmpty)
        XCTAssertEqual(Set(app.bubbles.bubbles.map(\.id)).subtracting(before), [], "no bubble")
    }
}
