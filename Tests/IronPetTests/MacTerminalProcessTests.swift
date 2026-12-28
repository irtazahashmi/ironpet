import XCTest
import IronPetCore
import IronPetKit
@testable import IronPet
@testable import IronPetMacServer

/// The Mac's side of the terminal socket with a real pseudo-terminal: what the phone types arrives, the size follows, and a closed
/// socket leaves no process behind.
@MainActor
final class MacTerminalProcessTests: XCTestCase {
    private var processes: [TerminalProcess] = []

    override func tearDown() async throws {
        for process in processes { process.hangUp() }
        processes = []
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private final class Collector {
        var text = ""
        var exit: Int??
    }

    private func spawn(_ argv: [String], cols: Int = 80, rows: Int = 24) throws -> (TerminalProcess, Collector) {
        let collector = Collector()
        let events = TerminalProcessEvents(output: { collector.text += String(decoding: $0, as: UTF8.self) }, exited: { collector.exit = .some($0) })
        let process = try XCTUnwrap(MacTerminalProcess.spawn(argv, cols, rows, events))
        processes.append(process)
        return (process, collector)
    }

    private func wait(_ what: String, timeout: TimeInterval = 8, until condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() { try? await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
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

    // S1: typing reaches the process and its output comes back.
    func testTypedBytesReachTheProcessAndOutputComesBack() async throws {
        let (process, collector) = try spawn(["cat"])
        process.write(Data("hello\r".utf8))
        await wait("the echo of the typed line") { collector.text.contains("hello") }
    }

    // S5: the rows and columns follow the phone's view.
    func testAResizeChangesTheSizeTheProcessSees() async throws {
        let (process, collector) = try spawn(["sh", "-c", "stty size; read line; stty size"], cols: 80, rows: 24)
        await wait("the first size") { collector.text.contains("24 80") }
        process.resize(cols: 132, rows: 43)
        process.write(Data("\r".utf8))
        await wait("the new size") { collector.text.contains("43 132") }
        await wait("the exit") { collector.exit != nil }
        XCTAssertEqual(collector.exit, .some(0))
    }

    func testAnExitReportsItsStatusAfterTheLastOutput() async throws {
        let (_, collector) = try spawn(["sh", "-c", "echo done; exit 3"])
        await wait("the exit") { collector.exit != nil }
        XCTAssertEqual(collector.exit, .some(3))
        XCTAssertTrue(collector.text.contains("done"))
    }

    // S4: closing ends the shell and the job it left in the background.
    func testHangUpEndsTheProcessAndItsBackgroundJob() async throws {
        let (process, _) = try spawn(["sh", "-c", "sleep 71.17 & exec sleep 73.19"])
        await wait("the processes to start") { self.running("sleep 73.19") && self.running("sleep 71.17") }
        process.hangUp()
        await wait("both to end", timeout: 5) { !self.running("sleep 73.19") && !self.running("sleep 71.17") }
    }

    func testAProcessThatIgnoresHangUpIsKilledAfterTheGracePeriod() async throws {
        let (process, _) = try spawn(["sh", "-c", "trap '' HUP; while :; do sleep 0.2; done # marker-79.23"])
        await wait("the shell to start") { self.running("marker-79.23") }
        process.hangUp()
        await wait("the shell to be killed", timeout: 6) { !self.running("marker-79.23") }
    }

    // Reading can stop and resume, so a phone that reads slowly slows the process.
    func testReadingStopsAndResumes() async throws {
        let (process, collector) = try spawn(["sh", "-c", "while :; do echo tick; sleep 0.05; done"])
        await wait("output") { !collector.text.isEmpty }
        process.setReading(false)
        try await Task.sleep(nanoseconds: 200_000_000)
        let held = collector.text.count
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(collector.text.count, held, "nothing is read while reading is off")
        process.setReading(true)
        await wait("output again") { collector.text.count > held }
    }

    func testACommandThatDoesNotExistEndsWithAnErrorStatus() async throws {
        let (_, collector) = try spawn(["definitely-not-a-command-7731"])
        await wait("the exit") { collector.exit != nil }
        XCTAssertNotEqual(collector.exit, .some(0))
    }
}
