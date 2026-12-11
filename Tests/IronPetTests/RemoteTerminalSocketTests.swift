@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// `/v1/terminal` over a real listener with a real pseudo-terminal: the upgrade rules, the approval check, and the cleanup.
@MainActor
final class RemoteTerminalSocketTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var token = ""

    override func setUp() async throws {
        TestMemory.isolate()
        h = RemoteServerHarness(chat: ChatSession(restore: false, speech: SpeechPlayer()))
        try await h.start()
        token = try await h.pairDevice().token
        _ = try h.api.dashboards.create(CreateDashboardRequest(
            id: "work", title: "Work", capabilities: .init(terminal: ["sh -c"]), script: "export default { view() { return Column([]); } };"))
    }

    override func tearDown() async throws { await h.stop() }

    private func socket(token: String?) -> URLSessionWebSocketTask {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(h.port)/v1/terminal")!)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let task = h.session.webSocketTask(with: request)
        task.resume()
        return task
    }

    private func next(_ task: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await task.receive() }
            group.addTask { try await Task.sleep(nanoseconds: 8_000_000_000); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func running(_ marker: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", marker]
        let out = Pipe()
        pgrep.standardOutput = out
        try? pgrep.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        pgrep.waitUntilExit()
        
        return pgrep.terminationStatus == 0
    }

    func testTheUpgradeNeedsADeviceToken() async throws {
        do { _ = try await next(socket(token: nil)); XCTFail("expected the upgrade to fail") } catch {}
        do { _ = try await next(socket(token: "ipt_nope")); XCTFail("expected the upgrade to fail") } catch {}
    }

    // S2: nothing starts for a dashboard that has not approved the prefix.
    func testAnUnapprovedDashboardGetsARefusalAndNoProcess() async throws {
        let task = socket(token: token)
        try await task.send(.string(TerminalClientMessage.open(dashboard: "work", command: ["sh", "-c", "exec sleep 81.41"], cols: 80, rows: 24).json))
        guard case .string(let text) = try await next(task) else { return XCTFail("expected text") }
        XCTAssertEqual(TerminalServerMessage.parse(text), .refused(reason: TerminalServerMessage.needsApproval))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(running("sleep 81.41"))
        task.cancel(with: .goingAway, reason: nil)
    }

    // S2: the approved prefix does not cover another command, and the phone cannot name another dashboard's approval.
    func testAnApprovedPrefixDoesNotCoverAnotherCommand() async throws {
        try h.api.dashboards.approve("work")
        let task = socket(token: token)
        try await task.send(.string(TerminalClientMessage.open(dashboard: "work", command: ["zsh"], cols: 80, rows: 24).json))
        guard case .string(let text) = try await next(task) else { return XCTFail("expected text") }
        XCTAssertEqual(TerminalServerMessage.parse(text), .refused(reason: TerminalServerMessage.needsApproval))
        task.cancel(with: .goingAway, reason: nil)
    }

    // S1, S5 and S4 through the socket.
    func testAnApprovedTerminalStreamsResizesAndEndsWhenTheSocketCloses() async throws {
        try h.api.dashboards.approve("work")
        let task = socket(token: token)
        let script = "stty size; read line; stty size; exec sleep 83.43"
        try await task.send(.string(TerminalClientMessage.open(dashboard: "work", command: ["sh", "-c", script], cols: 90, rows: 20).json))
        var output = ""
        var opened = false
        while !output.contains("20 90") {
            switch try await next(task) {
            case .string(let text): opened = opened || TerminalServerMessage.parse(text) == .opened
            case .data(let data): output += String(decoding: data, as: UTF8.self)
            @unknown default: break
            }
        }
        XCTAssertTrue(opened)
        try await task.send(.string(TerminalClientMessage.resize(cols: 120, rows: 40).json))
        try await task.send(.data(Data("\r".utf8)))
        while !output.contains("40 120") {
            if case .data(let data) = try await next(task) { output += String(decoding: data, as: UTF8.self) }
        }
        XCTAssertTrue(running("sleep 83.43"))
        // The connection drops without a close message.
        task.cancel(with: .goingAway, reason: nil)
        let end = Date().addingTimeInterval(6)
        while Date() < end, running("sleep 83.43") { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(running("sleep 83.43"), "the process is gone after the socket closed")
    }
}
