import XCTest
@testable import IronPetCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A process that never reports its exit and keeps its pipes open, like a child stuck in the kernel.
private final class StuckProcess: RunningProcess, @unchecked Sendable {
    let pid: Int32 = 0x7fff_fff0
    let input: FileHandle? = nil
    private let outPipe = Pipe(), errPipe = Pipe()
    var output: FileHandle? { outPipe.fileHandleForReading }
    var error: FileHandle? { errPipe.fileHandleForReading }
    var exit: ProcessExit? { nil }
    private let lock = NSLock()
    private var sent: [Int32] = []
    var signals: [Int32] { lock.withLock { sent } }
    func whenExited(_ handler: @escaping @Sendable (ProcessExit) -> Void) {}
    func terminate() { lock.withLock { sent.append(SIGTERM) } }
    func signalGroup(_ signal: Int32) { lock.withLock { sent.append(signal) } }
    func waitUntilExit() {}
}

private struct StuckSpawner: ProcessSpawner {
    let process: StuckProcess
    func spawn(_ spec: ProcessSpec) throws -> RunningProcess { process }
    func shell(command: String, environment: [String: String]?) throws -> RunningProcess { process }
}

#if os(Windows)
/// The same deadline guarantees on Windows, where the pipe readers block on a read instead of polling and there are no process groups.
final class CommandRunnerDeadlineTests: XCTestCase {
    private func run(_ command: String, timeout: TimeInterval, maxBytes: Int = CommandRunner.maxOutput) -> (CommandResult, TimeInterval) {
        let shell = ProcessSpec.shellInvocation(command)
        let start = Date()
        let result = CommandRunner.runBlocking(executable: shell.executable, arguments: shell.arguments, spawner: POSIXProcessSpawner(), timeout: timeout,
                                               environment: nil, stdin: nil, maxBytes: maxBytes)
        return (result, Date().timeIntervalSince(start))
    }

    func testACommandsOutputAndExitCodeAreCollected() {
        let (result, _) = run("echo hello& exit 3", timeout: 20)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        XCTAssertEqual(result.code, 3)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.truncated)
    }

    func testACommandThatNeverFinishesEndsAtTheDeadline() {
        let (result, seconds) = run("ping -n 60 127.0.0.1 > nul", timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertGreaterThanOrEqual(seconds, 0.9)
        XCTAssertLessThan(seconds, 1 + CommandRunner.killGrace + CommandRunner.reapGrace + 2)
    }

    func testOutputPastTheCapStopsTheCommand() {
        let (result, seconds) = run("for /l %i in (1,1,2000000) do @echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", timeout: 20, maxBytes: 1024)
        XCTAssertTrue(result.truncated)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.stdout.utf8.count, 1024)
        XCTAssertLessThan(seconds, 15)
    }

    func testAnExitThatIsNeverObservedStillReturnsAfterTheKill() {
        let process = StuckProcess()
        let start = Date()
        let result = CommandRunner.runBlocking(executable: "cmd.exe", arguments: [], spawner: StuckSpawner(process: process), timeout: 0.5,
                                               environment: nil, stdin: nil, maxBytes: 1024)
        let seconds = Date().timeIntervalSince(start)
        XCTAssertTrue(result.timedOut)
        XCTAssertNil(result.code)
        XCTAssertLessThan(seconds, 0.5 + CommandRunner.killGrace + CommandRunner.reapGrace + 1.5)
        XCTAssertEqual(process.signals.last, SIGKILL)
    }
}
#else
final class CommandRunnerDeadlineTests: XCTestCase {
    private func run(_ command: String, timeout: TimeInterval) -> (CommandResult, TimeInterval) {
        let start = Date()
        let result = CommandRunner.runBlocking(executable: "/bin/sh", arguments: ["-c", command], spawner: POSIXProcessSpawner(), timeout: timeout,
                                               environment: nil, stdin: nil, maxBytes: CommandRunner.maxOutput)
        return (result, Date().timeIntervalSince(start))
    }

    /// Running, not just present: a killed orphan stays a zombie in a container whose init does not reap it.
    private func isAlive(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let close = stat.lastIndex(of: ")") {
            let state = stat[stat.index(after: close)...].trimmingCharacters(in: .whitespaces).first
            return state != "Z" && state != "X"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ps", "-o", "stat=", "-p", String(pid)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return true }
        let state = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return !state.isEmpty && !state.hasPrefix("Z")
    }

    private func waitUntilGone(_ pids: [Int32]) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if pids.allSatisfy({ !isAlive($0) }) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func pids(in files: [URL]) -> [Int32] {
        files.compactMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    }

    private func temp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-\(name)-\(UUID().uuidString)")
    }

    func testACommandThatIgnoresSIGTERMIsKilledWithItsChildrenByTheDeadline() {
        let shellPID = temp("sh"), childPID = temp("child")
        defer { for url in [shellPID, childPID] { try? FileManager.default.removeItem(at: url) } }
        let (result, seconds) = run("echo $$ > '\(shellPID.path)'; trap '' TERM; sleep 600 & echo $! > '\(childPID.path)'; wait", timeout: 2)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(seconds, 2 + CommandRunner.killGrace + 2, "returns a few seconds after the 2 s timeout")
        XCTAssertGreaterThanOrEqual(seconds, 1.9)
        let pids = pids(in: [shellPID, childPID])
        XCTAssertEqual(pids.count, 2)
        XCTAssertTrue(waitUntilGone(pids), "SIGKILL reached the shell and the sleep it started")
    }

    func testAChildThatHoldsThePipesAfterTheShellExitsEndsAtTheDeadline() {
        let childPID = temp("holder")
        defer { try? FileManager.default.removeItem(at: childPID) }
        let (result, seconds) = run("sleep 600 & echo $! > '\(childPID.path)'; echo started", timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.stdout, "started\n")
        XCTAssertLessThan(seconds, 1 + CommandRunner.killGrace + 2)
        XCTAssertTrue(waitUntilGone(pids(in: [childPID])))
    }

    func testTheDeadlineHoldsWhileTheGlobalPoolIsFull() {
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<(ProcessInfo.processInfo.activeProcessorCount * 4 + 64) { DispatchQueue.global().async { release.wait() } }
        defer { for _ in 0..<1024 { release.signal() } }
        let (result, seconds) = run("trap '' TERM; sleep 600", timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(seconds, 1 + CommandRunner.killGrace + 2)
    }

    func testAnExitThatIsNeverObservedStillReturnsAfterSIGTERMAndSIGKILL() {
        let process = StuckProcess()
        let start = Date()
        let result = CommandRunner.runBlocking(executable: "/bin/sh", arguments: [], spawner: StuckSpawner(process: process), timeout: 0.5,
                                               environment: nil, stdin: nil, maxBytes: 1024)
        let seconds = Date().timeIntervalSince(start)
        XCTAssertTrue(result.timedOut)
        XCTAssertNil(result.code)
        XCTAssertLessThan(seconds, 0.5 + CommandRunner.killGrace + CommandRunner.reapGrace + 1.5)
        XCTAssertEqual(process.signals.first, SIGTERM)
        XCTAssertEqual(process.signals.last, SIGKILL)
    }

    func testOutputPastTheCapStopsTheCommand() {
        let (result, seconds) = run("yes", timeout: 20)
        XCTAssertTrue(result.truncated)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.stdout.utf8.count, CommandRunner.maxOutput)
        XCTAssertLessThan(seconds, 10)
    }

    func testManyRunsLeaveNoDefunctChildren() {
        for index in 0..<12 {
            let (result, _) = run(index % 3 == 0 ? "trap '' TERM; sleep 600" : "echo \(index)", timeout: 1)
            XCTAssertEqual(result.timedOut, index % 3 == 0)
        }
        XCTAssertEqual(defunctChildren(), [], "every child was reaped")
    }

    /// Children of this process in the zombie state, from `ps`. Waits a moment for the reaper threads.
    private func defunctChildren() -> [String] {
        let me = getpid()
        var found: [String] = []
        for _ in 0..<40 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-A", "-o", "pid=,ppid=,stat="]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            found = text.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
                .filter { $0.count >= 3 && $0[1] == String(me) && $0[2].hasPrefix("Z") }.map { $0.joined(separator: " ") }
            if found.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return found
    }
}
#endif
