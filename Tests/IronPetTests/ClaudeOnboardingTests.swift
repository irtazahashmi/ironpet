import Foundation
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class ClaudeOnboardingTests: XCTestCase {
    private func agent(_ id: String) -> ACPAgent { AgentCatalog.agent(id: id)! }

    func testUninstalledClaudeNavigatesThroughClaudeSetupScreenAndBack() async {
        let model = OnboardingAgentModel()
        model.loadPreview(installed: [], screen: .pick, hasClaudeDesktop: true)
        XCTAssertEqual(model.selected?.id, "claude")

        // Continue from pick -> claude setup screen.
        _ = await model.advance()
        XCTAssertEqual(model.screen, .claude)

        // Back from claude -> pick.
        XCTAssertTrue(model.back())
        XCTAssertEqual(model.screen, .pick)

        // Forward to claude, then forward to models.
        _ = await model.advance()
        XCTAssertEqual(model.screen, .claude)
        model.fetchModels = { _ in [ChatModel(id: "sonnet", name: "Sonnet")] }
        _ = await model.advance()
        XCTAssertEqual(model.screen, .models)

        // Back from models returns to claude setup screen (not pick).
        XCTAssertTrue(model.back())
        XCTAssertEqual(model.screen, .claude)
    }

    func testAlreadyInstalledClaudeSkipsClaudeSetupScreen() async {
        let model = OnboardingAgentModel()
        model.loadPreview(installed: [agent("claude")], screen: .pick)
        XCTAssertEqual(model.selected?.id, "claude")

        model.fetchModels = { _ in [ChatModel(id: "sonnet", name: "Sonnet")] }
        _ = await model.advance()
        XCTAssertEqual(model.screen, .models)

        // Back from models goes straight back to pick.
        XCTAssertTrue(model.back())
        XCTAssertEqual(model.screen, .pick)
    }

    func testTerminalLauncherIncludesManagedClaudePathInEnvironment() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-term-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            ClaudeAgent.directoryOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        let agentDir = dir.appendingPathComponent("claude-agent")
        try FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
        let fakeClaude = agentDir.appendingPathComponent("claude")
        try "#!/bin/sh\necho ok\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)
        ClaudeAgent.directoryOverride = agentDir

        // Direct native CLI Terminal command works with no JS runtime or bundled adapter at all.
        let direct = try XCTUnwrap(TerminalLauncher.claudeSignInCommand(programs: [:], path: "/nonexistent"))
        XCTAssertEqual(direct, "'\(fakeClaude.path)' 'auth' 'login' '--claudeai'")

        // Adapter-based shellCommand also propagates CLAUDE_CODE_EXECUTABLE pointing to the managed binary when adapter + runtime exist.
        let method = AuthMethod(json: [
            "id": "claude-ai-login",
            "name": "Claude Subscription",
            "type": "terminal",
            "args": ["--cli", "auth", "login", "--claudeai"],
        ])
        if let command = TerminalLauncher.shellCommand(agent: agent("claude"), method: method, spawner: POSIXProcessSpawner(),
                                                       programs: [:], path: "/nonexistent") {
            XCTAssertTrue(command.contains("CLAUDE_CODE_EXECUTABLE='\(fakeClaude.path)'"),
                          "expected CLAUDE_CODE_EXECUTABLE pointing to managed binary in: \(command)")
        }
    }
}
