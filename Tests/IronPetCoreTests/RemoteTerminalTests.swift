import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The terminal socket's rules, with a fake process in place of the Mac's pseudo-terminal.
@MainActor
final class RemoteTerminalTests: XCTestCase {
    @MainActor
    final class FakeProcess: TerminalProcess {
        var argv: [String] = []
        var written: [Data] = []
        var size: (cols: Int, rows: Int) = (0, 0)
        var hangUps = 0
        var readingChanges: [Bool] = []
        var events: TerminalProcessEvents!

        func write(_ data: Data) { written.append(data) }
        func resize(cols: Int, rows: Int) { size = (cols, rows) }
        func setReading(_ on: Bool) { readingChanges.append(on) }
        func hangUp() { hangUps += 1 }
    }

    private var sent: [RemoteTerminal.Output] = []
    private var process = FakeProcess()
    private var spawned = 0
    private var asked: [(String, [String])] = []

    private func makeTerminal(approving prefixes: [String] = ["hc attach"], spawnFails: Bool = false) -> RemoteTerminal {
        let allowed = Set(prefixes.map { "terminal:\($0)" })
        return RemoteTerminal(
            approved: { [unowned self] dashboard, command in
                asked.append((dashboard, command))
                return dashboard == "work" && DashboardRuntime.terminalAllowed(command, by: allowed)
            },
            spawn: { [unowned self] argv, cols, rows, events in
                spawned += 1
                guard !spawnFails else { return nil }
                process.argv = argv
                process.size = (cols, rows)
                process.events = events
                return process
            },
            send: { [unowned self] in sent.append($0) })
    }

    private func open(_ terminal: RemoteTerminal, command: [String] = ["hc", "attach", "t5"], dashboard: String = "work", cols: Int = 80, rows: Int = 24) {
        terminal.receive(text: TerminalClientMessage.open(dashboard: dashboard, command: command, cols: cols, rows: rows).json)
    }

    private var texts: [TerminalServerMessage] {
        sent.compactMap { if case .text(let text) = $0 { return TerminalServerMessage.parse(text) } else { return nil } }
    }

    private var output: Data {
        sent.reduce(into: Data()) { if case .binary(let data) = $1 { $0.append(data) } }
    }

    /// A fixed wait, for a test that asserts something did not happen. It is several flush intervals long.
    private func settle() async { try? await Task.sleep(for: .milliseconds(80)) }

    /// Polls `condition` until it is true, and fails with `message` after `timeout`. The output flush runs on a timer task, so a
    /// loaded runner can take much longer than the flush interval to deliver it.
    private func waitUntil(_ message: String, timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out waiting for \(message)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private var exitedSent: Bool { texts.contains { if case .exited = $0 { return true } else { return false } } }

    // MARK: Wire

    func testTheClientMessagesRoundTripAndClampTheSize() async {
        let open = TerminalClientMessage.open(dashboard: "work", command: ["hc", "attach"], cols: 80, rows: 24)
        XCTAssertEqual(TerminalClientMessage.parse(open.json), open)
        XCTAssertEqual(TerminalClientMessage.parse(TerminalClientMessage.resize(cols: 100, rows: 30).json), .resize(cols: 100, rows: 30))
        XCTAssertEqual(TerminalClientMessage.parse(TerminalClientMessage.close.json), .close)
        XCTAssertEqual(TerminalClientMessage.parse(TerminalClientMessage.resize(cols: 100_000, rows: 0).json), .resize(cols: 500, rows: 1))
        XCTAssertNil(TerminalClientMessage.parse(#"{"type":"terminal.open","dashboard":"","command":["a"],"cols":1,"rows":1}"#))
        XCTAssertNil(TerminalClientMessage.parse(#"{"type":"terminal.open","dashboard":"w","command":"zsh","cols":1,"rows":1}"#))
        XCTAssertNil(TerminalClientMessage.parse("not json"))
    }

    func testTheServerMessagesRoundTrip() async {
        for message in [TerminalServerMessage.opened, .refused(reason: "needs_approval"), .exited(status: 3), .exited(status: nil)] {
            XCTAssertEqual(TerminalServerMessage.parse(message.json), message)
        }
    }

    // MARK: S1 open, input, output, resize, close

    func testAnApprovedOpenStartsTheProcessAndStreamsBothWays() async {
        let terminal = makeTerminal()
        open(terminal, cols: 100, rows: 30)
        XCTAssertEqual(process.argv, ["hc", "attach", "t5"])
        XCTAssertEqual(process.size.cols, 100)
        XCTAssertEqual(process.size.rows, 30)
        XCTAssertEqual(texts, [.opened])

        terminal.receive(binary: Data("ls\r".utf8))
        XCTAssertEqual(process.written, [Data("ls\r".utf8)])

        process.events.output(Data("hello".utf8))
        process.events.output(Data(" world".utf8))
        await waitUntil("the output") { output.count >= "hello world".utf8.count }
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "hello world")
    }

    func testOutputIsGatheredIntoFramesNoLargerThanTheLimit() async {
        let terminal = makeTerminal()
        open(terminal)
        process.events.output(Data(repeating: 0x61, count: TerminalWire.maxFrame * 2 + 10))
        await waitUntil("all the output") { output.count >= TerminalWire.maxFrame * 2 + 10 }
        let frames = sent.compactMap { item -> Int? in if case .binary(let data) = item { return data.count } else { return nil } }
        XCTAssertEqual(frames, [TerminalWire.maxFrame, TerminalWire.maxFrame, 10])
    }

    func testAChattyProcessIsStoppedWhileTheSocketHasNotWrittenItsBacklog() async {
        let terminal = makeTerminal()
        open(terminal)
        // The socket never reports a write, so the backlog stays in flight and the rest waits here.
        for _ in 0..<40 { process.events.output(Data(repeating: 0x62, count: TerminalWire.maxFrame)) }
        await waitUntil("the first flush to fill the backlog") { output.count >= RemoteTerminal.maxInFlight }
        let sentBytes = output.count
        XCTAssertLessThanOrEqual(sentBytes, RemoteTerminal.maxInFlight + TerminalWire.maxFrame)
        XCTAssertEqual(process.readingChanges, [false], "the process is not read while the backlog is full")

        // The socket writes what it was given: the rest follows and reading resumes.
        terminal.wrote(sentBytes)
        var acknowledged = sentBytes
        await waitUntil("the rest of the output") {
            terminal.wrote(output.count - acknowledged)
            acknowledged = output.count
            return output.count == 40 * TerminalWire.maxFrame
        }
        XCTAssertEqual(output.count, 40 * TerminalWire.maxFrame)
        XCTAssertEqual(process.readingChanges.last, true)
    }

    func testAResizeReachesThePseudoTerminal() async {
        let terminal = makeTerminal()
        open(terminal)
        terminal.receive(text: TerminalClientMessage.resize(cols: 132, rows: 43).json)
        XCTAssertEqual(process.size.cols, 132)
        XCTAssertEqual(process.size.rows, 43)
    }

    func testInputAndResizeBeforeOpenAreIgnored() async {
        let terminal = makeTerminal()
        terminal.receive(binary: Data("x".utf8))
        terminal.receive(text: TerminalClientMessage.resize(cols: 10, rows: 10).json)
        XCTAssertEqual(spawned, 0)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAnInputFrameLargerThanTheLimitIsDropped() async {
        let terminal = makeTerminal()
        open(terminal)
        terminal.receive(binary: Data(repeating: 0x20, count: TerminalWire.maxFrame + 1))
        XCTAssertTrue(process.written.isEmpty)
    }

    func testTheExitStatusFollowsTheLastOutputAndHangsUpWhatIsLeft() async {
        let terminal = makeTerminal()
        open(terminal)
        process.events.output(Data("bye".utf8))
        process.events.exited(7)
        await waitUntil("the exit message") { exitedSent }
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "bye")
        XCTAssertEqual(texts, [.opened, .exited(status: 7)])
        guard case .text = sent.last else { return XCTFail("the exit message comes after the output") }
        XCTAssertEqual(process.hangUps, 1, "a job the shell left behind on the terminal is hung up too")
    }

    // MARK: S2 refused

    func testACommandThatIsNotApprovedStartsNothing() async {
        let terminal = makeTerminal()
        open(terminal, command: ["zsh"])
        XCTAssertEqual(spawned, 0)
        XCTAssertEqual(texts, [.refused(reason: TerminalServerMessage.needsApproval)])
        XCTAssertFalse(terminal.isOpen)
    }

    func testTheCheckComparesWholeWordsAndNamesTheDashboard() async {
        let terminal = makeTerminal()
        open(terminal, command: ["hcx", "attach"])
        open(terminal, command: ["hc"])
        open(terminal, command: ["hc", "attach", "t5"], dashboard: "other")
        XCTAssertEqual(spawned, 0)
        XCTAssertEqual(texts.count, 3)
        XCTAssertEqual(asked.map(\.0), ["work", "work", "other"])
    }

    func testADashboardWithNoTerminalApprovalGetsNoProcess() async {
        let terminal = makeTerminal(approving: [])
        open(terminal)
        XCTAssertEqual(spawned, 0)
        XCTAssertEqual(texts, [.refused(reason: TerminalServerMessage.needsApproval)])
    }

    func testAProcessThatCannotStartIsRefusedAsUnavailable() async {
        let terminal = makeTerminal(spawnFails: true)
        open(terminal)
        XCTAssertEqual(texts, [.refused(reason: TerminalServerMessage.unavailable)])
    }

    func testASecondOpenOnTheSameSocketIsRefusedAndKeepsTheFirst() async {
        let terminal = makeTerminal()
        open(terminal)
        open(terminal, command: ["hc", "attach", "t9"])
        XCTAssertEqual(spawned, 1)
        XCTAssertEqual(process.argv, ["hc", "attach", "t5"])
        XCTAssertEqual(texts, [.opened, .refused(reason: TerminalServerMessage.invalid)])
    }

    // MARK: S4 cleanup

    func testCloseHangsTheProcessUpAndSendsNothingMore() async {
        let terminal = makeTerminal()
        open(terminal)
        process.events.output(Data("late".utf8))
        terminal.close()
        await settle()
        XCTAssertEqual(process.hangUps, 1)
        XCTAssertTrue(output.isEmpty, "output still waiting when the card closed is dropped")
        XCTAssertFalse(terminal.isOpen)
        terminal.close()
        XCTAssertEqual(process.hangUps, 1, "a second close hangs up nothing")
    }

    func testTheCloseMessageHangsTheProcessUp() async {
        let terminal = makeTerminal()
        open(terminal)
        terminal.receive(text: TerminalClientMessage.close.json)
        XCTAssertEqual(process.hangUps, 1)
        terminal.receive(binary: Data("x".utf8))
        XCTAssertTrue(process.written.isEmpty)
    }

    func testAnOpenAfterCloseDoesNotStartAProcess() async {
        let terminal = makeTerminal()
        terminal.close()
        open(terminal)
        XCTAssertEqual(spawned, 0)
    }

    // MARK: S3 approval through the dashboards API

    func testThePhoneIsAskedForOpenTerminalsAndOnlyThatApprovalOpensOne() async throws {
        let rig = try ContractRig()
        let api = rig.api
        _ = try api.dashboards.create(CreateDashboardRequest(id: "work", title: "Work", capabilities: .init(run: ["gh pr list"], terminal: ["hc attach"]),
                                                  script: "export default { view() { return Column([]); } };"))
        // Before the decision the phone gets the row, marked pending, and nothing opens.
        let listed = try XCTUnwrap(RemoteDashboards(api: api).list()["dashboards"] as? [[String: Any]]).first
        let capabilities = try XCTUnwrap(listed?["capabilities"] as? [[String: Any]])
        let row = try XCTUnwrap(capabilities.first { $0["kind"] as? String == "terminal" })
        XCTAssertEqual(row["title"] as? String, "Open terminals")
        XCTAssertEqual((row["detail"] as? String)?.hasPrefix("hc attach."), true)
        XCTAssertEqual(listed?["approval"] as? String, "pending")
        XCTAssertEqual(listed?["pending_tokens"] as? [String], ["run:gh pr list", "terminal:hc attach"])
        XCTAssertFalse(api.dashboards.terminalAllowed("work", command: ["hc", "attach", "t5"]))

        // The phone approves the list it showed.
        _ = try RemoteDashboards(api: api).approve("work", ["tokens": ["run:gh pr list", "terminal:hc attach"]])
        XCTAssertTrue(api.dashboards.terminalAllowed("work", command: ["hc", "attach", "t5"]))
        XCTAssertFalse(api.dashboards.terminalAllowed("work", command: ["zsh"]))
        XCTAssertFalse(api.dashboards.terminalAllowed("missing", command: ["hc", "attach", "t5"]))
    }

    func testAskAgainThroughTheRemoteLayerPutsTheDashboardBackToPending() async throws {
        let rig = try ContractRig()
        let api = rig.api
        _ = try api.dashboards.create(CreateDashboardRequest(id: "work", title: "Work", capabilities: .init(prompt: true),
                                                  script: "export default { view() { return Column([]); } };"))
        _ = try RemoteDashboards(api: api).approve("work", ["tokens": ["prompt"]])
        let before = try XCTUnwrap(RemoteDashboards(api: api).list()["dashboards"] as? [[String: Any]]).first
        XCTAssertEqual(before?["approval"] as? String, "approved")
        XCTAssertEqual(before?["has_denied"] as? Bool, false)
        let answer = try RemoteDashboards(api: api).resetApproval("work")
        XCTAssertEqual(answer["approval"] as? String, "pending")
        XCTAssertEqual(answer["pending_tokens"] as? [String], ["prompt"])
        XCTAssertEqual(answer["decided"] as? Bool, false)
        XCTAssertThrowsError(try RemoteDashboards(api: api).resetApproval("missing"))
    }

    func testWideningTheListAsksTheNewPrefixAndKeepsTheOldOneOpen() async throws {
        let rig = try ContractRig()
        let api = rig.api
        _ = try api.dashboards.create(CreateDashboardRequest(id: "work", title: "Work", script: "export default { view() { return Column([]); } };"))
        _ = try api.dashboards.update(UpdateDashboardRequest(id: "work", capabilities: .init(terminal: ["tmux attach"])))
        _ = try RemoteDashboards(api: api).approve("work", ["tokens": ["terminal:tmux attach"]])
        _ = try api.dashboards.update(UpdateDashboardRequest(id: "work", capabilities: .init(terminal: ["tmux attach", "hc attach"])))
        let listed = try XCTUnwrap(RemoteDashboards(api: api).list()["dashboards"] as? [[String: Any]]).first
        XCTAssertEqual(listed?["pending_tokens"] as? [String], ["terminal:hc attach"])
        XCTAssertTrue(api.dashboards.terminalAllowed("work", command: ["tmux", "attach", "-t", "x"]))
        XCTAssertFalse(api.dashboards.terminalAllowed("work", command: ["hc", "attach", "t5"]))
    }
}
