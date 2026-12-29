import Foundation
import XCTest
@testable import IronPetHostKit

#if !os(Windows)
/// The record of the process groups the host started, and the sweep after a kill (S8), on a fake process table.
final class AgentGroupsTests: XCTestCase {
    private final class Table: ProcessTable, @unchecked Sendable {
        var processes: [Int32: ProcessIdentity] = [:]
        func identity(of pid: Int32) -> ProcessIdentity? { processes[pid] }
    }

    private final class Signals: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var sent: [(group: Int32, signal: Int32)] = []
        var aliveAfterTerm: Set<Int32> = []
        func send(_ group: Int32, _ signal: Int32) -> Int32 {
            lock.lock(); defer { lock.unlock() }
            if signal != 0 { sent.append((group, signal)) }
            return 0
        }
    }

    private var file: URL!
    private let agent = ProcessIdentity(pid: 4242, start: 1_000, path: "/usr/bin/agent")

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-groups-\(UUID().uuidString).json")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    private func groups(_ table: Table, _ signals: Signals) -> AgentGroups {
        AgentGroups(file: file, table: table, signalGroup: { signals.send($0, $1) }, pause: { _ in })
    }

    func testARecordedGroupSurvivesInTheFileAndIsSweptWhileItsLeaderIsTheSameProcess() {
        let table = Table()
        table.processes[4242] = agent
        let signals = Signals()
        groups(table, signals).record(pid: 4242)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // A new host on the same folder, the old one killed.
        let swept = groups(table, signals).sweep()
        XCTAssertEqual(swept, [4242])
        XCTAssertEqual(signals.sent.first?.group, 4242)
        XCTAssertEqual(signals.sent.first?.signal, SIGTERM)
        XCTAssertTrue(signals.sent.contains { $0.signal == SIGKILL }, "a leader that still has its identity after the grace gets SIGKILL")
        XCTAssertEqual(groups(table, Signals()).sweep(), [], "the file is cleared")
    }

    func testAReusedPidIsLeftAlone() {
        let table = Table()
        table.processes[4242] = agent
        let signals = Signals()
        groups(table, signals).record(pid: 4242)
        // The agent is gone and the system gave pid 4242 to another program, then to one with the same name but a later start.
        table.processes[4242] = ProcessIdentity(pid: 4242, start: 9_999, path: "/usr/bin/agent")
        XCTAssertEqual(groups(table, signals).sweep(), [])
        table.processes[4242] = ProcessIdentity(pid: 4242, start: 1_000, path: "/usr/bin/other")
        XCTAssertEqual(groups(table, signals).sweep(), [])
        table.processes[4242] = nil
        XCTAssertEqual(groups(table, signals).sweep(), [])
        XCTAssertTrue(signals.sent.isEmpty)
    }

    func testStopAllSignalsEveryRecordedGroup() {
        let table = Table()
        table.processes[4242] = agent
        table.processes[4343] = ProcessIdentity(pid: 4343, start: 2_000, path: "/bin/sh")
        let signals = Signals()
        let recorder = groups(table, signals)
        recorder.record(pid: 4242)
        recorder.record(pid: 4343)
        recorder.stopAll()
        XCTAssertEqual(Set(signals.sent.filter { $0.signal == SIGTERM }.map(\.group)), [4242, 4343])
        XCTAssertTrue(recorder.recorded.isEmpty)
    }

    func testTheRealTableNamesThisProcess() throws {
        let identity = try XCTUnwrap(SystemProcessTable().identity(of: getpid()))
        XCTAssertEqual(identity.pid, getpid())
        XCTAssertFalse(identity.path.isEmpty)
        XCTAssertEqual(SystemProcessTable().identity(of: getpid()), identity)
    }
}
#endif
