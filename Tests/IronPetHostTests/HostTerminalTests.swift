#if os(Linux)
import Foundation
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// `/v1/terminal` on the Linux host with a real pseudo-terminal, in a temporary data folder. Made-up dashboard and commands only.
@MainActor
final class HostTerminalTests: XCTestCase {
    private var host: HostApp?

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-terminal-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    private func running(_ marker: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        pgrep.arguments = ["pgrep", "-f", marker]
        pgrep.standardOutput = Pipe()
        try? pgrep.run()
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    private func waitFor(_ socket: TestSocket, _ text: String) async throws {
        for _ in 0..<500 where !String(decoding: socket.binary, as: UTF8.self).contains(text) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(String(decoding: socket.binary, as: UTF8.self).contains(text), "the output has \(text): \(String(decoding: socket.binary, as: UTF8.self))")
    }

    // S1 and S2: the host starts the command, typed text reaches it, a resize changes its size, and closing the socket ends it.
    func testTheHostRunsTheCommandTakesInputResizesAndEndsItWhenTheSocketCloses() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Terminal host", autoAllowPairing: true))
        try await app.start()
        host = app
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Terminal rig \(UUID().uuidString.prefix(6))", nodeID: nil,
                                           kind: .windows, pollInterval: .milliseconds(50)).run()
        let dashboard = "work-\(UUID().uuidString.prefix(8).lowercased())"
        _ = try app.api.dashboards.create(CreateDashboardRequest(
            id: dashboard, title: "Work", capabilities: .init(terminal: ["sh -c"]), script: "export default { view() { return Column([]); } };"))
        try app.api.dashboards.approve(dashboard)

        let socket = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/terminal", token: paired.token)
        let script = "printf hello; read x; echo got:$x; stty size; read y; stty size; exec sleep 83.79"
        try await socket.send(text: TerminalClientMessage.open(dashboard: dashboard, command: ["sh", "-c", script], cols: 90, rows: 20).json)
        try await waitFor(socket, "hello")
        XCTAssertEqual(socket.texts.compactMap(TerminalServerMessage.parse).first, .opened)
        try await socket.send(binary: Data("typed\r".utf8))
        try await waitFor(socket, "20 90")
        XCTAssertTrue(String(decoding: socket.binary, as: UTF8.self).contains("got:typed"))
        try await socket.send(text: TerminalClientMessage.resize(cols: 120, rows: 40).json)
        try await socket.send(binary: Data("\r".utf8))
        try await waitFor(socket, "40 120")
        XCTAssertTrue(running("sleep 83.79"))
        try await socket.close(code: .goingAway)
        for _ in 0..<80 where running("sleep 83.79") { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(running("sleep 83.79"), "no process is left after the socket closed")
    }
}
#endif
