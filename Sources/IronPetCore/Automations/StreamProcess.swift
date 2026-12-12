import Foundation

#if os(Windows)
/// Windows has no process groups, `killpg` or `fcntl`. This stub keeps `StreamEngine` compiling there, and starting a stream
/// automation fails with a clear message, until the Windows host brings its own implementation.
package final class StreamProcess: @unchecked Sendable {
    package enum Exit: Equatable {
        case code(Int32)
        case signal(Int32)

        package var summary: String {
            switch self {
            case .code(let c): return "exit code \(c)"
            case .signal(let s): return "signal \(s)"
            }
        }
        package var clean: Bool { self == .code(0) }
    }

    package let pid: Int32 = 0

    package struct SpawnError: Error, LocalizedError {
        package init(message: String) {
            self.message = message
        }

        package let message: String
        package var errorDescription: String? { message }
    }

    package init(command: String, spawner: ProcessSpawner, environment: [String: String], maxLine: Int, grace: TimeInterval,
         onLine: @escaping (String) -> Void, onStderr: @escaping (String) -> Void,
         onLong: @escaping () -> Void, onExit: @escaping (Exit) -> Void) throws {
        throw SpawnError(message: "Stream automations are not supported on Windows yet.")
    }

    package var groupAlive: Bool { false }
    package func terminate() {}
    package func waitForGroup(until deadline: Date) {}
    package func terminateAndWait(timeout: TimeInterval) {}
}
#else

/// A long-running `/bin/sh -c command` in its own process group. Each stdout line goes to `onLine`, stderr to `onStderr`.
/// Stopping signals the whole group, so children of the command do not outlive it.
///
/// Callbacks run on the main queue, in the order the output arrived.
package final class StreamProcess: @unchecked Sendable {
    package enum Exit: Equatable {
        case code(Int32)
        case signal(Int32)

        package var summary: String {
            switch self {
            case .code(let c): return "exit code \(c)"
            case .signal(let s): return "signal \(s)"
            }
        }
        package var clean: Bool { self == .code(0) }
    }

    package let pid: pid_t
    private let process: RunningProcess
    private let queue = DispatchQueue(label: "ironpet.stream-process")
    private let maxLine: Int
    private let grace: TimeInterval
    private var outSource: DispatchSourceRead?
    private var errSource: DispatchSourceRead?
    private var outFD: Int32
    private var errFD: Int32
    private var outBuffer = Data()
    private var errBuffer = Data()
    private var outSkipping = false
    private var finished = false
    private let onLine: (String) -> Void
    private let onStderr: (String) -> Void
    private let onLong: () -> Void
    private let onExit: (Exit) -> Void

    package struct SpawnError: Error, LocalizedError {
        package init(message: String) {
            self.message = message
        }

        package let message: String
        package var errorDescription: String? { message }
    }

    package init(command: String, spawner: ProcessSpawner, environment: [String: String], maxLine: Int, grace: TimeInterval,
         onLine: @escaping (String) -> Void, onStderr: @escaping (String) -> Void,
         onLong: @escaping () -> Void, onExit: @escaping (Exit) -> Void) throws {
        self.maxLine = maxLine
        self.grace = grace
        self.onLine = onLine
        self.onStderr = onStderr
        self.onLong = onLong
        self.onExit = onExit

        // A new process group (pgid = pid), so stopping signals the command's children too.
        let spec = ProcessSpec.shell(command, environment: environment)
        let process = try spawner.spawn(spec)
        guard let out = process.output, let err = process.error else { throw SpawnError(message: "the process has no output pipes") }
        self.process = process
        pid = process.pid
        outFD = out.fileDescriptor
        errFD = err.fileDescriptor
        queue.async { [self] in
            outSource = makeSource(outFD) { [self] data in feed(data, into: &outBuffer, line: true) }
            errSource = makeSource(errFD) { [self] data in feed(data, into: &errBuffer, line: false) }
        }
        process.whenExited { [self] result in
            let exit: Exit
            switch result {
            case .code(let code): exit = .code(code)
            case .signal(let signal): exit = .signal(signal)
            }
            queue.async { [self] in finish(exit) }
        }
    }

    /// Whether any process of the command's group is still alive (a zombie leader counts until it is reaped).
    package var groupAlive: Bool { killpg(pid, 0) == 0 }

    /// SIGTERM to the whole group, then SIGKILL to whatever is left after the grace time. Safe to call twice.
    package func terminate() {
        killpg(pid, SIGTERM)
        scheduleKill()
    }

    /// Blocks until the group is gone or `deadline` passes, then sends SIGKILL to what is left. Call `terminate()` first. For app quit.
    package func waitForGroup(until deadline: Date) {
        while groupAlive, Date() < deadline { usleep(20_000) }
        if groupAlive { killpg(pid, SIGKILL) }
    }

    /// SIGTERM, wait up to `timeout` seconds, then SIGKILL.
    package func terminateAndWait(timeout: TimeInterval) {
        killpg(pid, SIGTERM)
        waitForGroup(until: Date().addingTimeInterval(timeout))
    }

    private func scheduleKill() {
        queue.asyncAfter(deadline: .now() + grace) { [pid] in
            // ESRCH when the group is already gone, so a reused pid is not signalled in practice.
            if killpg(pid, 0) == 0 { killpg(pid, SIGKILL) }
        }
    }

    private func makeSource(_ fd: Int32, _ handle: @escaping (Data) -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, !finished else { return }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &chunk, chunk.count)
            if n > 0 { handle(Data(chunk[0..<n])) } else if n == 0 { source.cancel() }
        }
        source.resume()
        return source
    }

    private func feed(_ data: Data, into buffer: inout Data, line isStdout: Bool) {
        var start = data.startIndex
        while start < data.endIndex {
            if let newline = data[start...].firstIndex(of: 0x0A) {
                if isStdout, outSkipping {
                    outSkipping = false
                } else {
                    buffer.append(data[start..<newline])
                    emit(&buffer, stdout: isStdout)
                }
                start = data.index(after: newline)
            } else {
                if !(isStdout && outSkipping) { buffer.append(data[start...]) }
                if isStdout, buffer.count > maxLine {
                    buffer.removeAll()
                    outSkipping = true
                    DispatchQueue.main.async { [onLong] in onLong() }
                } else if !isStdout, buffer.count > maxLine { buffer.removeFirst(buffer.count - maxLine) }
                start = data.endIndex
            }
        }
    }

    private func emit(_ buffer: inout Data, stdout: Bool) {
        var bytes = buffer
        buffer.removeAll()
        if bytes.last == 0x0D { bytes.removeLast() }
        let text = String(decoding: bytes, as: UTF8.self)
        if stdout {
            guard bytes.count <= maxLine else { DispatchQueue.main.async { [onLong] in onLong() }; return }
            DispatchQueue.main.async { [onLine] in onLine(text) }
        } else {
            DispatchQueue.main.async { [onStderr] in onStderr(text) }
        }
    }

    /// Runs on `queue` after the leader was reaped: reads what is left in the pipes, stops anything the command left behind,
    /// closes the pipes and reports the exit.
    private func finish(_ exit: Exit) {
        guard !finished else { return }
        for fd in [outFD, errFD] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        for (fd, isOut) in [(outFD, true), (errFD, false)] {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                if isOut { feed(Data(chunk[0..<n]), into: &outBuffer, line: true) } else { feed(Data(chunk[0..<n]), into: &errBuffer, line: false) }
            }
        }
        if !outBuffer.isEmpty, !outSkipping { emit(&outBuffer, stdout: true) }
        if !errBuffer.isEmpty { emit(&errBuffer, stdout: false) }
        finished = true
        outSource?.cancel()
        errSource?.cancel()
        try? process.output?.close()
        try? process.error?.close()
        // Children that outlived the shell are stopped too.
        if killpg(pid, 0) == 0 {
            killpg(pid, SIGTERM)
            scheduleKill()
        }
        DispatchQueue.main.async { [onExit] in onExit(exit) }
    }
}
#endif
