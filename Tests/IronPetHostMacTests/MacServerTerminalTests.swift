import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetMacServer

/// `/v1/terminal` on the Mac server, with a real pseudo-terminal and a desktop client, in a temporary data folder. Made-up dashboard
/// and commands only.
@MainActor
final class MacServerTerminalTests: XCTestCase {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-terminal-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1) }
        return root
    }()

    private var host: HostApp?
    private let session = URLSession(configuration: .ephemeral)

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    /// Every test makes a dashboard of its own, because the tests share one data folder.
    private func start() async throws -> (HostApp, String, String) {
        _ = Self.root
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Terminal host", autoAllowPairing: true))
        MacHostExtras.install(on: app)
        try await app.start()
        host = app
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Terminal rig \(UUID().uuidString.prefix(6))", nodeID: nil,
                                           kind: .windows, pollInterval: .milliseconds(50)).run()
        let dashboard = "work-\(UUID().uuidString.prefix(8).lowercased())"
        _ = try app.api.dashboards.create(CreateDashboardRequest(
            id: dashboard, title: "Work", capabilities: .init(terminal: ["sh -c"]), script: "export default { view() { return Column([]); } };"))
        try app.api.dashboards.approve(dashboard)
        return (app, paired.token, dashboard)
    }

    private func socket(_ app: HostApp, _ token: String) throws -> URLSessionWebSocketTask {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(try XCTUnwrap(app.server.port))/v1/terminal")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.resume()
        return task
    }

    private func next(_ task: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await task.receive() }
            group.addTask { try await Task.sleep(nanoseconds: 10_000_000_000); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Reads frames until the output has `text`, and returns what was read.
    private func read(_ task: URLSessionWebSocketTask, until text: String, from output: String = "") async throws -> String {
        var output = output
        while !output.contains(text) {
            if case .data(let data) = try await next(task) { output += String(decoding: data, as: UTF8.self) }
        }
        return output
    }

    private func running(_ marker: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", marker]
        pgrep.standardOutput = Pipe()
        try? pgrep.run()
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    // S1 and S2: the host starts the command, typed text reaches it, a resize changes its size, and closing the socket ends it.
    func testTheHostRunsTheCommandTakesInputResizesAndEndsItWhenTheSocketCloses() async throws {
        let (app, token, dashboard) = try await start()
        let task = try socket(app, token)
        let script = "printf hello; read x; echo got:$x; stty size; read y; stty size; exec sleep 83.77"
        try await task.send(.string(TerminalClientMessage.open(dashboard: dashboard, command: ["sh", "-c", script], cols: 90, rows: 20).json))
        guard case .string(let first) = try await next(task) else { return XCTFail("expected the opened message") }
        XCTAssertEqual(TerminalServerMessage.parse(first), .opened)
        var output = try await read(task, until: "hello")
        try await task.send(.data(Data("typed\r".utf8)))
        output = try await read(task, until: "20 90", from: output)
        XCTAssertTrue(output.contains("got:typed"), "typed text reached the process: \(output)")
        try await task.send(.string(TerminalClientMessage.resize(cols: 120, rows: 40).json))
        try await task.send(.data(Data("\r".utf8)))
        output = try await read(task, until: "40 120", from: output)
        XCTAssertTrue(running("sleep 83.77"))
        task.cancel(with: .goingAway, reason: nil)
        let end = Date().addingTimeInterval(8)
        while Date() < end, running("sleep 83.77") { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(running("sleep 83.77"), "no process is left after the socket closed")
    }

    // A command the dashboard has not approved starts nothing.
    func testACommandOutsideTheApprovedPrefixIsRefused() async throws {
        let (app, token, dashboard) = try await start()
        let task = try socket(app, token)
        try await task.send(.string(TerminalClientMessage.open(dashboard: dashboard, command: ["sleep", "83.78"], cols: 80, rows: 24).json))
        guard case .string(let text) = try await next(task) else { return XCTFail("expected text") }
        XCTAssertEqual(TerminalServerMessage.parse(text), .refused(reason: TerminalServerMessage.needsApproval))
        XCTAssertFalse(running("sleep 83.78"))
        task.cancel(with: .goingAway, reason: nil)
    }
}
