import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore

#if !os(Windows)
/// The built host as a child process with the stub agent: quit and SIGTERM end the agent groups (S7), a SIGKILL leaves a record the next
/// start acts on (S8), and the data survives (S9), and the agent bridge and the hook post answer (S10).
final class HostProcessLifeTests: XCTestCase {
    private var folders: [URL] = []
    private var hosts: [HostProcess] = []

    override func setUp() async throws {
        pkill("sleep 3611")
    }

    override func tearDown() async throws {
        hosts.forEach { $0.stop() }
        hosts = []
        pkill("sleep 3611")
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// The pids whose whole command line is exactly `pattern`, so a shell or another agent's command that only mentions it never matches.
    private func pids(_ pattern: String) -> [Int32] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-fx", pattern]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
    }

    /// Ends the leftover sleeps of an earlier run, each by its own pid.
    private func pkill(_ pattern: String) {
        for pid in pids(pattern) { kill(pid, SIGKILL) }
    }

    private func pgrep(_ pattern: String) -> Bool { !pids(pattern).isEmpty }

    private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    private func newRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-life-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let folder = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let stub = try XCTUnwrap([folder, folder.appendingPathComponent("debug")].map { $0.appendingPathComponent("IronPetStubAgent") }
            .first { FileManager.default.fileExists(atPath: $0.path) }, "build IronPetStubAgent first")
        try FileManager.default.copyItem(at: stub, to: url.appendingPathComponent("bin/cursor-agent"))
        folders.append(url)
        return url
    }

    private func freePort() throws -> Int {
        let holder = try PortHolder()
        defer { holder.close() }
        return holder.port
    }

    private func start(_ root: URL, port: Int, tick: String = "30", agentInstalled: Bool = true) async throws -> HostProcess {
        let path = agentInstalled ? root.appendingPathComponent("bin").path + ":" + LoginShell.processPath() : "/usr/bin:/bin"
        let host = try HostProcess(root: root.appendingPathComponent("data"), arguments: ["--port", String(port), "--auto-allow"],
                                   environment: ["IRONPET_LOGIN_PATH": path, "IRONPET_AUTOMATION_TICK": tick])
        hosts.append(host)
        let listening = await host.wait(for: "listening port=\(port)", seconds: 30)
        XCTAssertTrue(listening, host.text)
        return host
    }

    private struct Client {
        let port: Int
        let token: String

        @discardableResult
        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: Any) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.timeoutInterval = 15
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) ?? [:])
        }
    }

    private func pair(_ host: HostProcess, port: Int, name: String = "Life client") async throws -> Client {
        let line = try XCTUnwrap(host.text.split(separator: "\n").first { $0.hasPrefix("pairing loopback ") }, host.text)
        let link = try PairingLink(parsing: String(line.dropFirst("pairing loopback ".count)))
        let paired = try await PairingFlow(link: link, deviceName: name, nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
        return Client(port: port, token: paired.token)
    }

    /// Makes agent 1 the stub, which `cursor-agent` on the PATH is, and sends it the prompt that starts `sleep 3611` in its group.
    private func runSleepTurn(_ client: Client) async throws {
        let records = try await client.call("GET", "/v1/agent-records").json as? [String: Any]
        let first = try XCTUnwrap((records?["agents"] as? [[String: Any]])?.first?["id"] as? String, "\(String(describing: records))")
        let patched = try await client.call("PATCH", "/v1/agent-records/\(first)", ["agentCli": "cursor"])
        XCTAssertEqual(patched.status, 200, "\(patched.json)")
        let sent = try await client.call("POST", "/v1/chat/current/messages", ["text": "run sleep 3611 please", "client_id": UUID().uuidString])
        XCTAssertTrue((200..<300).contains(sent.status), "\(sent)")
        let started = await waitUntil(60) { self.pgrep("sleep 3611") }
        XCTAssertTrue(started, "the stub did not start its child")
    }

    func testQuitStopsEveryAgentGroupAnswersAndExitsZero() async throws {
        let root = try newRoot()
        let port = try freePort()
        let host = try await start(root, port: port)
        let client = try await pair(host, port: port)
        try await runSleepTurn(client)
        let quit = try await client.call("POST", "/v1/server/quit")
        XCTAssertEqual(quit.status, 202)
        let status = await host.exitStatus(within: 15)
        XCTAssertEqual(status, 0)
        let gone = await waitUntil(5) { !self.pgrep("sleep 3611") }
        XCTAssertTrue(gone, "the agent's child is still running")
    }

    func testSIGTERMStopsEveryAgentGroupAndExitsZero() async throws {
        let root = try newRoot()
        let port = try freePort()
        let host = try await start(root, port: port)
        let client = try await pair(host, port: port)
        try await runSleepTurn(client)
        kill(host.process.processIdentifier, SIGTERM)
        let status = await host.exitStatus(within: 15)
        XCTAssertEqual(status, 0)
        let gone = await waitUntil(5) { !self.pgrep("sleep 3611") }
        XCTAssertTrue(gone, "the agent's child is still running")
    }

    func testAKilledHostLeavesGroupsTheNextStartStopsAndTheDataReadsBackIdentical() async throws {
        let root = try newRoot()
        let port = try freePort()
        let first = try await start(root, port: port, tick: "1")
        let client = try await pair(first, port: port)
        // Data of every kind the brief names.
        let item = try await client.call("POST", "/v1/suggestions/manual", ["title": "Remember the milk"])
        XCTAssertTrue((200..<300).contains(item.status), "\(item)")
        let due = Date().addingTimeInterval(4)
        let definition = ["name": "Due in the gap", "trigger": ["type": "once", "at": ISO8601DateFormatter().string(from: due)],
                          "action": ["type": "bubble", "title": "ran"]] as [String: Any]
        let made = try await client.call("POST", "/v1/automations", definition)
        XCTAssertTrue((200..<300).contains(made.status), "\(made)")
        try await runSleepTurn(client)
        let threadBefore = try await waitForReply(client)
        let inboxBefore = try await client.call("GET", "/v1/suggestions").json as? NSDictionary
        let automationsBefore = try await client.call("GET", "/v1/automations").json as? NSDictionary

        // The host dies before the automation is due, with the agent's group running.
        first.kill9()
        XCTAssertTrue(pgrep("sleep 3611"), "the child should outlive a killed host")
        let record = root.appendingPathComponent("data/agent-groups.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        try await Task.sleep(nanoseconds: 5_000_000_000)

        let second = try await start(root, port: port, tick: "1")
        let gone = await waitUntil(10) { !self.pgrep("sleep 3611") }
        XCTAssertTrue(gone, "the next start did not stop the dead host's group")

        // The same token still answers, and every list reads back identical.
        let me = try await client.call("GET", "/v1/devices/me")
        XCTAssertEqual(me.status, 200)
        let threadAfter = try await client.call("GET", "/v1/chat/current")
        XCTAssertEqual(Self.itemTexts(threadAfter.json), threadBefore)
        let inboxAfter = try await client.call("GET", "/v1/suggestions").json as? NSDictionary
        XCTAssertEqual(inboxAfter, inboxBefore)
        let automationsAfter = try await client.call("GET", "/v1/automations").json as? NSDictionary
        XCTAssertEqual((automationsAfter?["automations"] as? [[String: Any]])?.map { $0["id"] as? String },
                       (automationsBefore?["automations"] as? [[String: Any]])?.map { $0["id"] as? String })

        // The automation that came due while the host was down ran once.
        let id = try XCTUnwrap(((made.json as? [String: Any])?["id"]) as? String)
        var count = 0
        for _ in 0..<200 where count < 1 {
            count = try await runCount(client, id)
            if count < 1 { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(count, 1, "the automation did not run after the restart")
        // It does not run again on the next ticks.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let again = try await runCount(client, id)
        XCTAssertEqual(again, 1)
        _ = second
    }

    /// #1380: a message the chat showed when the agent never started a session (it is not installed) is still there after a SIGKILL.
    func testAMessageToAnAgentThatIsNotInstalledSurvivesAKilledHost() async throws {
        let root = try newRoot()
        let port = try freePort()
        let first = try await start(root, port: port, agentInstalled: false)
        let client = try await pair(first, port: port)
        let sent = try await client.call("POST", "/v1/chat/current/messages", ["text": "hello from the lost chat", "client_id": UUID().uuidString])
        XCTAssertTrue((200..<300).contains(sent.status), "\(sent)")
        var before: [String] = []
        for _ in 0..<150 where !before.contains(where: { $0.contains("not found") }) {
            before = Self.itemTexts(try await client.call("GET", "/v1/chat/current").json)
            if !before.contains(where: { $0.contains("not found") }) { try await Task.sleep(nanoseconds: 200_000_000) }
        }
        XCTAssertTrue(before.contains("hello from the lost chat"), "\(before)")
        XCTAssertTrue(before.contains(where: { $0.contains("not found") }), "\(before)")
        // Past the saver's delay, then no quit handler runs.
        try await Task.sleep(nanoseconds: 2_000_000_000)
        first.kill9()

        _ = try await start(root, port: port, agentInstalled: false)
        let after = try await client.call("GET", "/v1/chat/current")
        XCTAssertEqual(Self.itemTexts(after.json), before)
    }

    private func runCount(_ client: Client, _ id: String) async throws -> Int {
        let history = try await client.call("GET", "/v1/automations/\(id)/history")
        let object = history.json as? [String: Any]
        return ((object?["runs"] ?? object?["history"]) as? [Any] ?? (history.json as? [Any]) ?? []).count
    }

    private static func itemTexts(_ json: Any) -> [String] {
        ((json as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    }

    private func waitForReply(_ client: Client) async throws -> [String] {
        for _ in 0..<150 {
            let chat = try await client.call("GET", "/v1/chat/current")
            let texts = Self.itemTexts(chat.json)
            if texts.contains(where: { $0.contains("stub reply") }) { return texts }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTFail("no reply")
        return []
    }

    // MARK: S10

    func testTheHookPostAnswersWithinASecondAndTheStdioBridgeReachesTheServer() async throws {
        let root = try newRoot()
        let port = try freePort()
        let host = try await start(root, port: port)
        let data = root.appendingPathComponent("data")
        let agentPort = try XCTUnwrap(Int(try String(contentsOf: data.appendingPathComponent("port"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let token = try String(contentsOf: data.appendingPathComponent("token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        // The hook script posts to the port in the file with the token. Without an event server on this host it may get a 404, never a hang.
        var hook = URLRequest(url: URL(string: "http://127.0.0.1:\(agentPort)/event")!)
        hook.httpMethod = "POST"
        hook.timeoutInterval = 1
        hook.setValue(token, forHTTPHeaderField: "x-ironpet-token")
        hook.setValue("claude", forHTTPHeaderField: "x-ironpet-source")
        hook.setValue("SessionStart", forHTTPHeaderField: "x-ironpet-event")
        hook.httpBody = Data("{}".utf8)
        let begin = Date()
        let (_, response) = try await URLSession.shared.data(for: hook)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 1)
        XCTAssertTrue([204, 404].contains((response as? HTTPURLResponse)?.statusCode ?? 0))

        // `ironpet mcp`, the stdio bridge, reads the same files and reaches the agent listener.
        let bridge = Process()
        bridge.executableURL = try HostProcess.executable()
        bridge.arguments = ["mcp"]
        bridge.environment = ProcessInfo.processInfo.environment.merging(["IRONPET_ROOT": data.path]) { $1 }
        let input = Pipe(), output = Pipe()
        bridge.standardInput = input
        bridge.standardOutput = output
        try bridge.run()
        input.fileHandleForWriting.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n".utf8))
        // The bridge answers on its own, or the test ends it after ten seconds.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if bridge.isRunning { bridge.terminate() } }
        let line: String = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let text = output.fileHandleForReading.availableData
                continuation.resume(returning: String(decoding: text, as: UTF8.self))
            }
        }
        bridge.terminate()
        XCTAssertTrue(line.contains("\"tools\""), line)
        _ = host
    }
}
#endif
