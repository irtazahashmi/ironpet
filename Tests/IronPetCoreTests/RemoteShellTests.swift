import XCTest
@testable import IronPetCore

// The tests start real POSIX processes and probe them with kill(2), so Windows builds none of them.
#if !os(Windows)
#if canImport(Glibc)
import Glibc
#endif

/// The run registry behind `shell_run`, `shell_output` and `shell_stop` (#1250), with real processes.
final class RemoteShellTests: XCTestCase {
    private var folder: URL!
    private var shell: RemoteShell!
    private let clock = ClockBox(Date(timeIntervalSince1970: 1_796_500_000))

    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date { lock.lock(); defer { lock.unlock() }; return date }
        func advance(_ seconds: TimeInterval) { lock.lock(); date = date.addingTimeInterval(seconds); lock.unlock() }
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-shell-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        shell = RemoteShell(grace: 0.5, now: { [clock] in clock.now })
    }

    override func tearDown() {
        shell.stopAll()
        try? FileManager.default.removeItem(at: folder)
    }

    private func text(_ result: Result<String, RemoteFailure>, file: StaticString = #filePath, line: UInt = #line) -> String {
        switch result {
        case .success(let text): return text
        case .failure(let failure): XCTFail("failed: \(failure.message)", file: file, line: line); return ""
        }
    }

    private func run(_ command: String, device: String = "a", _ extra: [String: Any] = [:]) async -> Result<String, RemoteFailure> {
        var arguments: [String: Any] = ["command": command, "cwd": folder.path]
        for (key, value) in extra { arguments[key] = value }
        return await shell.run(arguments, device: device)
    }

    /// True while the process runs. A killed process that nobody reaped is a zombie: `kill(pid, 0)` still succeeds for it, and in a Linux
    /// container whose first process does not reap orphans (the CI job's) it stays one. A zombie has run its last instruction, so it counts as gone.
    private func alive(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        // /proc/<pid>/stat is "pid (name) state ...", and the name may hold spaces and parentheses, so read after the last ")".
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let close = stat.lastIndex(of: ")") else { return true }
        return stat[stat.index(after: close)...].split(separator: " ").first != "Z"
    }

    private func waitUntilGone(_ pid: Int32, within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !alive(pid) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return !alive(pid)
    }

    private func pid(in name: String) async throws -> Int32 {
        let url = folder.appendingPathComponent(name)
        for _ in 0..<100 {
            if let value = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), let pid = Int32(value) { return pid }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("no pid file \(name)")
        return 0
    }

    // MARK: Plain runs

    func testACommandReturnsItsExitCodeAndBothStreams() async throws {
        let ok = text(await run("echo out; echo err 1>&2"))
        XCTAssertTrue(ok.hasPrefix("Exit code 0."), ok)
        XCTAssertTrue(ok.contains("stdout:\nout"), ok)
        XCTAssertTrue(ok.contains("stderr:\nerr"), ok)
        let failed = text(await run("exit 3"))
        XCTAssertTrue(failed.hasPrefix("Exit code 3."), failed)
        XCTAssertTrue(failed.contains("(no output)"))
        let cwd = text(await run("pwd"))
        XCTAssertTrue(cwd.contains(folder.path), cwd)
    }

    func testABadArgumentIsAFailureAndStartsNothing() async throws {
        for arguments in [["command": ""], ["command": "echo hi", "cwd": "relative/path"], ["command": "echo hi", "cwd": folder.appendingPathComponent("missing").path],
                          ["command": "echo hi", "run_id": "bad id!"]] as [[String: Any]] {
            let result = await shell.run(arguments, device: "a")
            guard case .failure = result else { return XCTFail("expected a failure for \(arguments)") }
        }
        XCTAssertEqual(shell.count(device: "a"), 0)
    }

    // MARK: S4

    func testALongRunKeepsRunningReadsOnlyNewOutputAndStopsWithItsChild() async throws {
        let started = text(await run("echo one; sleep 30 & echo $! > child.pid; sleep 2; echo two; wait", ["wait_seconds": 1]))
        XCTAssertTrue(started.hasPrefix("Still running as "), started)
        XCTAssertTrue(started.contains("shell_output") && started.contains("shell_stop"))
        XCTAssertTrue(started.contains("one"))
        let id = try XCTUnwrap(started.split(separator: " ").dropFirst(3).first.map(String.init))
        let child = try await pid(in: "child.pid")
        XCTAssertTrue(alive(child))

        let next = text(await shell.output(["id": id, "wait_seconds": 5], device: "a"))
        XCTAssertTrue(next.contains("two"), next)
        XCTAssertFalse(next.contains("one"), "only what is new: \(next)")
        let nothing = text(await shell.output(["id": id, "wait_seconds": 0], device: "a"))
        XCTAssertTrue(nothing.contains("(no new output)"), nothing)
        let all = text(await shell.output(["id": id, "wait_seconds": 0, "from_start": true], device: "a"))
        XCTAssertTrue(all.contains("one") && all.contains("two"), all)

        let stopped = text(await shell.stop(["id": id], device: "a"))
        XCTAssertTrue(stopped.contains("Stopped"), stopped)
        let gone = await waitUntilGone(child, within: 3)
        XCTAssertTrue(gone, "the sleep outlived shell_stop")
    }

    func testAFinishedRunReportsItsExitOnLaterReads() async throws {
        let first = text(await run("sleep 1; exit 4", ["wait_seconds": 0]))
        let id = try XCTUnwrap(first.split(separator: " ").dropFirst(3).first.map(String.init))
        let end = text(await shell.output(["id": id, "wait_seconds": 5], device: "a"))
        XCTAssertTrue(end.hasPrefix("Exit code 4."), end)
    }

    // MARK: S5

    func testTheSameRunIdStartsNothingTwiceEvenAfterTheClientGaveUp() async throws {
        let marker = folder.appendingPathComponent("lines.txt")
        let command = "echo started >> '\(marker.path)'; sleep 30"
        let first = Task { await run(command, ["run_id": "r-1", "wait_seconds": 10]) }
        try await Task.sleep(nanoseconds: 400_000_000)
        first.cancel()
        _ = await first.value
        let again = text(await run(command, ["run_id": "r-1", "wait_seconds": 0]))
        XCTAssertTrue(again.hasPrefix("Still running as r-1"), again)
        let third = text(await run(command, ["run_id": "r-1", "wait_seconds": 0]))
        XCTAssertTrue(third.hasPrefix("Still running as r-1"), third)
        let lines = try String(contentsOf: marker, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(shell.count(device: "a"), 1)
    }

    func testARepeatedRunIdAnswersFromTheStartOfAFinishedRun() async throws {
        _ = text(await run("echo hello", ["run_id": "done-1"]))
        let again = text(await run("echo hello", ["run_id": "done-1"]))
        XCTAssertTrue(again.hasPrefix("Exit code 0."), again)
        XCTAssertTrue(again.contains("hello"), again)
    }

    // MARK: S6

    func testStoppingADeviceEndsItsCommandsAndForgetsThem() async throws {
        _ = text(await run("sleep 30 & echo $! > a.pid; wait", ["wait_seconds": 0, "run_id": "ra"]))
        _ = text(await run("sleep 30 & echo $! > b.pid; wait", device: "b", ["wait_seconds": 0, "run_id": "rb"]))
        let a = try await pid(in: "a.pid"), b = try await pid(in: "b.pid")
        shell.stopAll(device: "a")
        let goneA = await waitUntilGone(a, within: 3)
        XCTAssertTrue(goneA)
        XCTAssertTrue(alive(b), "another device's command keeps running")
        guard case .failure(let failure) = await shell.output(["id": "ra"], device: "a") else { return XCTFail("the run should be forgotten") }
        XCTAssertEqual(failure.status, 404)
        shell.stopAll()
        let goneB = await waitUntilGone(b, within: 3)
        XCTAssertTrue(goneB)
    }

    // MARK: S7

    func testOutputPastTheCapKeepsTheFirst4KiBAndLast28KiBWithAMarker() async throws {
        let reply = text(await run("head -c 100000 /dev/zero | tr '\\0' 'a'"))
        XCTAssertTrue(reply.contains("[\(100_000 - 32_768) bytes cut]"), String(reply.prefix(200)))
        let body = reply.components(separatedBy: "stdout:\n")[1]
        XCTAssertEqual(body.filter { $0 == "a" }.count, 32_768)
        XCTAssertTrue(body.hasPrefix(String(repeating: "a", count: 4096) + "\n[67232 bytes cut]\n"))
    }

    func testAStreamKeepsOnlyItsLastMiBInMemoryAndSaysHowMuchWasLost() async throws {
        let size = 2 * 1024 * 1024 + 5
        let reply = text(await run("head -c \(size) /dev/zero | tr '\\0' 'a'", ["wait_seconds": 10]))
        XCTAssertTrue(reply.hasPrefix("Exit code 0."), String(reply.prefix(100)))
        XCTAssertTrue(reply.contains("[\(size - 32_768) bytes cut]"), String(reply.prefix(300)))
    }

    func testACommandPastItsTimeoutIsStoppedAndSaysSo() async throws {
        let reply = text(await run("sleep 30", ["timeout_seconds": 1, "wait_seconds": 6]))
        XCTAssertTrue(reply.contains("Timed out after 1 s"), reply)
    }

    // MARK: S8

    func testADeviceReadsAndStopsOnlyItsOwnRuns() async throws {
        _ = text(await run("sleep 30 & echo $! > own.pid; wait", ["run_id": "mine", "wait_seconds": 0]))
        let child = try await pid(in: "own.pid")
        for failure in [await shell.output(["id": "mine"], device: "other"), await shell.stop(["id": "mine"], device: "other")] {
            guard case .failure(let error) = failure else { return XCTFail("another device reached the run") }
            XCTAssertEqual(error.status, 404)
        }
        XCTAssertTrue(alive(child))
        // The same run id on another device is a different run.
        let other = text(await run("echo other", device: "other", ["run_id": "mine"]))
        XCTAssertTrue(other.contains("other"), other)
    }

    // MARK: Memory

    func testAFinishedRunIsDroppedAnHourAfterItEnded() async throws {
        _ = text(await run("echo hi", ["run_id": "old"]))
        clock.advance(RemoteShell.retention - 60)
        guard case .success = await shell.output(["id": "old", "wait_seconds": 0], device: "a") else { return XCTFail("dropped too early") }
        clock.advance(120)
        guard case .failure(let failure) = await shell.output(["id": "old", "wait_seconds": 0], device: "a") else { return XCTFail("kept too long") }
        XCTAssertEqual(failure.status, 404)
    }
}
#endif
