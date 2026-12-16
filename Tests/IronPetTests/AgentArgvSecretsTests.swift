import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// No secret ironpet holds appears in the arguments of a process an agent session starts. The fake adapter does what the Claude adapter
/// does with the MCP servers of `session/new`: it starts a child with them as `--mcp-config <json>`.
@MainActor
final class AgentArgvSecretsTests: XCTestCase {
    private var dir: URL!

    private static let adapter = #"""
    #!/usr/bin/env python3
    import json, os, subprocess, sys
    def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
    children = []
    for line in sys.stdin:
        m = json.loads(line); method, mid, p = m.get("method"), m.get("id"), m.get("params", {})
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": []}})
        elif method == "session/new":
            servers = p.get("mcpServers", [])
            code = "import time; time.sleep(60)"
            children.append(subprocess.Popen([sys.executable, "-c", code, "--mcp-config", json.dumps({"mcpServers": servers})]))
            for s in servers:
                if s.get("command"):
                    children.append(subprocess.Popen([sys.executable, "-c", code, s["command"]] + s.get("args", [])))
            open(os.environ["FAKE_PIDS"], "w").write(str(os.getpid()))
            send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s1"}})
        elif method == "session/prompt":
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    for c in children: c.kill()
    """#

    override func setUpWithError() throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-argv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("fake-adapter")
        try Self.adapter.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        setenv("FAKE_PIDS", dir.appendingPathComponent("pid").path, 1)
    }

    override func tearDown() {
        unsetenv("FAKE_PIDS")
        try? FileManager.default.removeItem(at: dir)
    }

    /// The command lines of the adapter and everything it started, from `ps`.
    private func descendantArguments() throws -> [String] {
        let adapter = try XCTUnwrap(Int(try String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8)))
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,args="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try ps.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        var rows: [(pid: Int, parent: Int, args: String)] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int(parts[0]), let parent = Int(parts[1]) else { continue }
            rows.append((pid, parent, String(parts[2])))
        }
        var tree: Set<Int> = [adapter]
        var grew = true
        while grew {
            grew = false
            for row in rows where tree.contains(row.parent) && tree.insert(row.pid).inserted { grew = true }
        }
        return rows.filter { tree.contains($0.pid) }.map(\.args)
    }

    func testNoComposioCredentialIsInTheArgumentsOfAnyProcessAnAgentSessionStarts() async throws {
        let token = "fake-composio-\(UUID().uuidString)"
        let store = ComposioCredentialStore(store: InMemorySecretStore())
        store.save(ComposioCredential(kind: .apiKey, secret: token))
        let composio = ComposioAPI(store: store, transport: { _ in (Data(), 404) })
        await composio.loadCredential()
        XCTAssertTrue(composio.isSignedIn)

        // The list `AppDelegate.registerMCPServer` installs.
        let saved = ACPBackend.defaultMCPServers
        defer { ACPBackend.defaultMCPServers = saved }
        let servers = MCPEndpoint.defaultServers(executable: "/usr/bin/true", isolatedRoot: nil)
        ACPBackend.defaultMCPServers = { servers }

        let agent = ACPAgent(id: "fake", name: "Fake", command: dir.appendingPathComponent("fake-adapter").path, args: [], helper: nil)
        let backend = ACPBackend(agent: agent, spawner: POSIXProcessSpawner())
        var events: [AgentEvent] = []
        await backend.runTurn(ACPTurn(prompt: "hi", preamble: "", workspace: dir, resume: nil, model: nil, images: [], files: [])) { events.append($0) }
        defer { backend.shutdown() }

        let arguments = try descendantArguments()
        XCTAssertGreaterThanOrEqual(arguments.count, 2, "the adapter and its children were found")
        XCTAssertEqual(arguments.filter { $0.contains(token) }.count, 0, "processes with the credential in their arguments")
    }
}
