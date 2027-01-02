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

#if os(Windows)
import Foundation
import IronPetKit
import WinSDK
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// `/v1/terminal` on the Windows host with a real ConPTY, in a temporary data folder. Made-up dashboard and commands only. The shell
/// is PowerShell, the default of `terminal.windowsShell`, so every command here also runs through `WindowsTerminalCommand`.
@MainActor
final class HostWindowsTerminalTests: XCTestCase {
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

    /// A process by pid. The handle is opened while the process lives, so a reused pid is never mistaken for it.
    private final class Watch {
        let handle: UnsafeMutableRawPointer
        let pid: DWORD
        init?(pid: DWORD) {
            // SYNCHRONIZE
            guard let handle = OpenProcess(0x0010_0000, false, pid) else { return nil }
            self.handle = handle
            self.pid = pid
        }

        var isRunning: Bool { WaitForSingleObject(handle, 0) == DWORD(WAIT_TIMEOUT) }
        deinit { CloseHandle(handle) }
    }

    private func connect(prefix: [String], command: [String], cols: Int = 90, rows: Int = 20) async throws -> TestSocket {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Terminal host", autoAllowPairing: true))
        try await app.start()
        host = app
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Terminal rig \(UUID().uuidString.prefix(6))", nodeID: nil,
                                           kind: .windows, pollInterval: .milliseconds(50)).run()
        let dashboard = "work-\(UUID().uuidString.prefix(8).lowercased())"
        _ = try app.api.dashboards.create(CreateDashboardRequest(
            id: dashboard, title: "Work", capabilities: .init(terminal: prefix), script: "export default { view() { return Column([]); } };"))
        try app.api.dashboards.approve(dashboard)
        let socket = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/terminal", token: paired.token)
        try await socket.send(text: TerminalClientMessage.open(dashboard: dashboard, command: command, cols: cols, rows: rows).json)
        return socket
    }

    private func output(_ socket: TestSocket) -> String { String(decoding: socket.binary, as: UTF8.self) }

    private func waitFor(_ socket: TestSocket, _ pattern: String, seconds: Int = 20) async throws -> NSTextCheckingResult {
        let regex = try NSRegularExpression(pattern: pattern)
        for _ in 0..<(seconds * 50) {
            let text = output(socket)
            if let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) { return match }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let shown = output(socket).suffix(1500).replacingOccurrences(of: "\u{1b}", with: "<ESC>").replacingOccurrences(of: "\r", with: "<CR>").replacingOccurrences(of: "\n", with: "<LF>")
        XCTFail("the output has /\(pattern)/: \(shown)")
        throw CancellationError()
    }

    private func capture(_ match: NSTextCheckingResult, _ group: Int, in socket: TestSocket) throws -> String {
        let text = output(socket)
        return String(text[try XCTUnwrap(Range(match.range(at: group), in: text))])
    }

    // S1: the shell starts in the user's folder, takes typed text, follows a resize and shows UTF-8.
    func testTheShellStartsInTheUsersFolderTakesInputResizesAndShowsUTF8() async throws {
        let socket = try await connect(prefix: ["cmd"], command: ["cmd"])
        _ = try await waitFor(socket, "Microsoft Windows")
        XCTAssertEqual(socket.texts.compactMap(TerminalServerMessage.parse).first, .opened)
        try await socket.send(binary: Data("echo HOME=%CD%=END\r".utf8))
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["USERPROFILE"])
        let match = try await waitFor(socket, "(?<!echo )HOME=([^\\r\\n%\\x{1b}]+?)=END")
        XCTAssertEqual(try capture(match, 1, in: socket).lowercased(), home.lowercased(), "the shell starts in USERPROFILE")

        try await socket.send(binary: Data("echo äöü ┌─┐ END2\r".utf8))
        _ = try await waitFor(socket, "(?<!echo )äöü ┌─┐ END2")

        try await socket.send(binary: Data("mode con\r".utf8))
        _ = try await waitFor(socket, "Columns:\\s+90")
        try await socket.send(text: TerminalClientMessage.resize(cols: 120, rows: 40).json)
        try await socket.send(binary: Data("mode con\r".utf8))
        _ = try await waitFor(socket, "Columns:\\s+120")
        try await socket.close(code: .goingAway)
    }

    // S2: closing the card ends the shell and the child it started within 2 s.
    func testClosingTheSocketEndsTheShellAndItsChildWithinTwoSeconds() async throws {
        let script = "$p = Start-Process ping -ArgumentList '-t','127.0.0.1' -PassThru -NoNewWindow; Write-Host ('PINGPID=' + $p.Id + ' SELF=' + $PID + ' END'); $p.WaitForExit()"
        let socket = try await connect(prefix: ["powershell"], command: ["powershell", "-NoProfile", "-Command", script])
        let match = try await waitFor(socket, "PINGPID=(\\d+) SELF=(\\d+) END")
        let child = try XCTUnwrap(Watch(pid: DWORD(try XCTUnwrap(UInt32(try capture(match, 1, in: socket))))))
        let shell = try XCTUnwrap(Watch(pid: DWORD(try XCTUnwrap(UInt32(try capture(match, 2, in: socket))))))
        XCTAssertTrue(child.isRunning)
        XCTAssertTrue(shell.isRunning)
        let closed = Date()
        try await socket.close(code: .goingAway)
        while (child.isRunning || shell.isRunning), Date().timeIntervalSince(closed) < 2.5 { try await Task.sleep(nanoseconds: 50_000_000) }
        let took = Date().timeIntervalSince(closed)
        print("S2: both processes ended \(String(format: "%.2f", took)) s after the socket closed")
        XCTAssertFalse(child.isRunning, "the child is gone \(took) s after the socket closed")
        XCTAssertFalse(shell.isRunning, "the shell is gone \(took) s after the socket closed")
    }

    // S3: 50 MB of output arrive and the exit follows them.
    func testFiftyMegabytesOfOutputArriveAndTheExitFollows() async throws {
        let script = "$s = 'x' * 1023; 1..51200 | ForEach-Object { [Console]::Out.WriteLine($s) }; Write-Host 'BIG-DONE'"
        let started = Date()
        let socket = try await connect(prefix: ["powershell"], command: ["powershell", "-NoProfile", "-Command", script], cols: 200, rows: 50)
        var exited = false
        for _ in 0..<(180 * 20) where !exited {
            exited = socket.texts.compactMap(TerminalServerMessage.parse).contains { if case .exited = $0 { return true } else { return false } }
            if !exited { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        let took = Date().timeIntervalSince(started)
        print("S3: \(socket.binary.count) bytes, exit seen: \(exited), \(String(format: "%.1f", took)) s, messages \(socket.texts)")
        XCTAssertTrue(exited, "terminal.exit arrived")
        XCTAssertFalse(socket.isClosed, "the connection did not drop")
        XCTAssertGreaterThanOrEqual(socket.binary.count, 50 * 1024 * 1024, "every byte of the output arrived")
        XCTAssertTrue(output(socket).contains("BIG-DONE"))
        try await socket.close(code: .goingAway)
    }
}
#endif
