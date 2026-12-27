import Foundation

/// The commands a paired Mac runs on this Mac with "Run commands and change files on this Mac" on: `shell_run`, `shell_output` and
/// `shell_stop`. Every run belongs to the device that started it, is keyed by the run id the device sent (or one made here), and keeps
/// running after the call that started it returns. A device reads and stops only its own runs.
///
/// A run is `$SHELL -c <command>` in its own process group with stdin on `/dev/null`. Stopping signals the group, so the command's children
/// stop with it. The registry keeps the last `keptBytes` of each stream, and drops a run `retention` seconds after it ended.
package final class RemoteShell: @unchecked Sendable { // `lock` guards `runs` and every `Run` field once a run is in `runs`.
    package static let shellRunName = "shell_run"
    package static let shellOutputName = "shell_output"
    package static let shellStopName = "shell_stop"
    package static let names = [shellRunName, shellOutputName, shellStopName]

    /// The longest a call waits: the client's request timeout is 15 s.
    package static let maxWait = 10
    package static let defaultWait = 8
    package static let defaultTimeout = 600
    package static let maxTimeout = 86_400
    /// A reply keeps the first `headBytes` and the last `tailBytes` of each stream.
    package static let headBytes = 4 * 1024
    package static let tailBytes = 28 * 1024
    /// What a run keeps of each stream in memory.
    package static let keptBytes = 1024 * 1024
    package static let retention: TimeInterval = 3600
    /// Seconds between SIGTERM and SIGKILL.
    package static let defaultGrace: TimeInterval = 2

    private let spawner: ProcessSpawner
    private let now: @Sendable () -> Date
    private let grace: TimeInterval
    private let lock = NSLock()
    private var runs: [String: [String: Run]] = [:] // device id, then run id. Guarded by `lock`.

    package init(spawner: ProcessSpawner = POSIXProcessSpawner(), grace: TimeInterval = RemoteShell.defaultGrace, now: @escaping @Sendable () -> Date = Date.init) {
        self.spawner = spawner
        self.grace = grace
        self.now = now
    }

    // MARK: One run

    /// One stream of a run: the last `keptBytes` of it, and how far the device has read.
    private struct Stream {
        var data = Data()
        /// Bytes dropped from the front, so `data` starts at this offset of the whole stream.
        var dropped = 0
        var total: Int { dropped + data.count }
        /// The offset the device has been shown up to.
        var read = 0

        mutating func append(_ chunk: Data) {
            data.append(chunk)
            if data.count > RemoteShell.keptBytes {
                let excess = data.count - RemoteShell.keptBytes
                data.removeFirst(excess)
                dropped += excess
            }
        }

        /// What is new since `read` (or everything kept), and how many bytes before it memory no longer holds.
        func slice(fromStart: Bool) -> (bytes: Data, lost: Int) {
            let from = fromStart ? 0 : read
            if from < dropped { return (data, dropped - from) }
            return (data.suffix(from: data.startIndex + (from - dropped)), 0)
        }
    }

    private final class Run: @unchecked Sendable { // Mutated only under `RemoteShell.lock`; `process` is set before the run is published.
        let id: String
        let device: String
        let command: String
        let cwd: String
        let started: Date
        var process: RunningProcess?
        var out = Stream()
        var err = Stream()
        var exit: ProcessExit?
        var ended: Date?
        var timedOut = false
        var stopped = false
        var timeout: Int

        init(id: String, device: String, command: String, cwd: String, started: Date, timeout: Int) {
            self.id = id
            self.device = device
            self.command = command
            self.cwd = cwd
            self.started = started
            self.timeout = timeout
        }
    }

    // MARK: Calls

    /// Called once when a command has started, and once when it ended with the code (or the negated signal).
    package struct Hooks: Sendable {
        package var started: @Sendable (_ runID: String, _ command: String, _ cwd: String) -> Void
        /// The exit code, the negated signal number for a signal, or nil when the command never started.
        package var ended: @Sendable (_ runID: String, _ exitCode: Int?) -> Void

        package init(started: @escaping @Sendable (String, String, String) -> Void = { _, _, _ in },
                     ended: @escaping @Sendable (String, Int?) -> Void = { _, _ in }) {
            self.started = started
            self.ended = ended
        }
    }

    /// `shell_run`. A known `run_id` of the same device starts nothing and answers with that run's state and output from the start.
    package func run(_ arguments: [String: Any], device: String, hooks: Hooks = Hooks()) async -> Result<String, RemoteFailure> {
        guard let command = arguments["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalid("command is required"))
        }
        let wait = Self.seconds(arguments["wait_seconds"], default: Self.defaultWait, range: 0...Self.maxWait)
        let timeout = Self.seconds(arguments["timeout_seconds"], default: Self.defaultTimeout, range: 1...Self.maxTimeout)
        var requested: String?
        if let raw = arguments["run_id"] {
            guard let id = raw as? String, !id.isEmpty, id.count <= 128, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
                return .failure(.invalid("run_id must be 1 to 128 letters, digits, - or _"))
            }
            requested = id
        }
        let directory: String
        switch Self.resolveFolder(arguments["cwd"]) {
        case .success(let path): directory = path
        case .failure(let failure): return .failure(failure)
        }

        let run: Run
        let fromStart: Bool
        lock.lock()
        prune()
        if let requested, let known = runs[device]?[requested] {
            run = known
            fromStart = true
            lock.unlock()
        } else {
            let id = requested ?? String(UUID().uuidString.lowercased().prefix(8))
            if runs[device]?[id] != nil { lock.unlock(); return .failure(.invalid("run_id \(id) is in use")) }
            let made = Run(id: id, device: device, command: command, cwd: directory, started: now(), timeout: timeout)
            hooks.started(id, command, directory)
            do {
                try start(made, hooks: hooks)
            } catch {
                lock.unlock()
                hooks.ended(id, nil)
                return .failure(RemoteFailure(status: 500, code: "spawn_failed", message: "could not start the command: \(error.localizedDescription)"))
            }
            runs[device, default: [:]][id] = made
            run = made
            fromStart = false
            lock.unlock()
        }
        await waitFor(run, seconds: wait, newOutput: false)
        return .success(reply(run, fromStart: fromStart))
    }

    /// `shell_output`: only what is new since the last read, or everything kept with `from_start`.
    package func output(_ arguments: [String: Any], device: String) async -> Result<String, RemoteFailure> {
        let run: Run
        switch find(arguments, device: device) {
        case .success(let found): run = found
        case .failure(let failure): return .failure(failure)
        }
        let wait = Self.seconds(arguments["wait_seconds"], default: Self.defaultWait, range: 0...Self.maxWait)
        let fromStart = arguments["from_start"] as? Bool ?? false
        await waitFor(run, seconds: wait, newOutput: !fromStart)
        return .success(reply(run, fromStart: fromStart))
    }

    /// `shell_stop`: SIGTERM to the group, SIGKILL after the grace time. Answers with what is new and that it stopped.
    package func stop(_ arguments: [String: Any], device: String) async -> Result<String, RemoteFailure> {
        let run: Run
        switch find(arguments, device: device) {
        case .success(let found): run = found
        case .failure(let failure): return .failure(failure)
        }
        lock.lock()
        let running = run.exit == nil
        if running { run.stopped = true }
        lock.unlock()
        if running {
            signal(run)
            await waitFor(run, seconds: Int(grace.rounded(.up)) + 1, newOutput: false)
        }
        return .success(reply(run, fromStart: false))
    }

    /// Stops every run of the device and forgets them, when the device is revoked or its switch goes off.
    package func stopAll(device: String) {
        lock.lock()
        let gone = runs[device].map { Array($0.values) } ?? []
        runs[device] = nil
        for run in gone where run.exit == nil { run.stopped = true }
        lock.unlock()
        for run in gone { signal(run) }
    }

    /// Stops every run, for Revoke all and when the server stops.
    package func stopAll() {
        lock.lock()
        let gone = runs.values.flatMap { Array($0.values) }
        runs = [:]
        for run in gone where run.exit == nil { run.stopped = true }
        lock.unlock()
        for run in gone { signal(run) }
    }

    /// How many runs of the device the registry holds, finished ones included.
    package func count(device: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return runs[device]?.count ?? 0
    }

    // MARK: Starting and stopping

    /// Spawns the process and wires its pipes. Called with `lock` held.
    private func start(_ run: Run, hooks: Hooks) throws {
        var environment = LoginShell.environment()
        environment["TERM"] = environment["TERM"] ?? "dumb"
        let (executable, arguments) = Self.invocation(run.command, environment: environment)
        let spec = ProcessSpec(executable: executable, arguments: arguments, environment: environment, directory: run.cwd,
                               input: .null, output: .pipe, error: .pipe, ownProcessGroup: true)
        let process = try spawner.spawn(spec)
        run.process = process
        let readers = DispatchGroup()
        for (handle, isOut) in [(process.output, true), (process.error, false)] {
            guard let handle else { continue }
            readers.enter()
            let thread = Thread { [weak self] in
                // `availableData` returns what is there, and an empty value at the end of the stream. `read(upToCount:)` would wait for a full block.
                while case let data = handle.availableData, !data.isEmpty {
                    guard let self else { break }
                    self.lock.lock()
                    if isOut { run.out.append(data) } else { run.err.append(data) }
                    self.lock.unlock()
                }
                try? handle.close()
                readers.leave()
            }
            thread.name = "ironpet.shell-reader"
            thread.start()
        }
        process.whenExited { [weak self] exit in
            // A child that kept the pipes open must not hold the reply: wait a moment for them, then stop what is left.
            _ = readers.wait(timeout: .now() + 1)
            guard let self else { return }
            self.signalLeftovers(of: run)
            let code: Int
            switch exit {
            case .code(let value): code = Int(value)
            case .signal(let value): code = -Int(value)
            }
            // The log row has its exit code before any reply can say the command ended.
            hooks.ended(run.id, code)
            self.lock.lock()
            run.exit = exit
            run.ended = self.now()
            self.lock.unlock()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(run.timeout)) { [weak self, weak run] in
            guard let self, let run else { return }
            self.lock.lock()
            let running = run.exit == nil
            if running { run.timedOut = true }
            self.lock.unlock()
            if running { self.signal(run) }
        }
    }

    private func signal(_ run: Run) {
        guard let process = run.process else { return }
        #if os(Windows)
        process.terminate()
        #else
        process.signalGroup(SIGTERM)
        let pid = process.pid
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            // ESRCH when the group is gone, so a reused pid is not signalled in practice.
            if pid > 1, killpg(pid, 0) == 0 { killpg(pid, SIGKILL) }
        }
        #endif
    }

    /// Children that outlived the shell stop with it.
    private func signalLeftovers(of run: Run) {
        #if !os(Windows)
        guard let pid = run.process?.pid, pid > 1, killpg(pid, 0) == 0 else { return }
        killpg(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { if killpg(pid, 0) == 0 { killpg(pid, SIGKILL) } }
        #endif
    }

    private static func invocation(_ command: String, environment: [String: String]) -> (String, [String]) {
        #if os(Windows)
        return ProcessSpec.shellInvocation(command)
        #else
        let preferred = environment["SHELL"] ?? ProcessInfo.processInfo.environment["SHELL"]
        for candidate in [preferred, "/bin/zsh", "/bin/sh"] {
            if let candidate, FileManager.default.isExecutableFile(atPath: candidate) { return (candidate, ["-c", command]) }
        }
        return ProcessSpec.shellInvocation(command)
        #endif
    }

    // MARK: Waiting and replying

    /// Waits until the run ends, `seconds` pass or (with `newOutput`) something new arrives.
    private func waitFor(_ run: Run, seconds: Int, newOutput: Bool) async {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while true {
            lock.lock()
            let done = run.exit != nil || (newOutput && (run.out.total > run.out.read || run.err.total > run.err.read))
            lock.unlock()
            if done || Date() >= deadline { return }
            do { try await Task.sleep(nanoseconds: 25_000_000) } catch { return }
        }
    }

    /// The text of a reply, and the read marks move to the end of what it shows.
    private func reply(_ run: Run, fromStart: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        let out = run.out.slice(fromStart: fromStart), err = run.err.slice(fromStart: fromStart)
        run.out.read = run.out.total
        run.err.read = run.err.total
        let status: String
        if let exit = run.exit {
            switch exit {
            case .code(let code): status = run.timedOut ? "Timed out after \(run.timeout) s and was stopped (exit code \(code))." : (run.stopped ? "Stopped (exit code \(code))." : "Exit code \(code).")
            case .signal(let signal): status = run.timedOut ? "Timed out after \(run.timeout) s and was stopped (signal \(signal))." : (run.stopped ? "Stopped (signal \(signal))." : "Ended by signal \(signal).")
            }
        } else {
            let seconds = Int(now().timeIntervalSince(run.started))
            status = "Still running as \(run.id) after \(seconds) s. Read more with shell_output, stop it with shell_stop (id \(run.id))."
        }
        var text = status
        let stdout = Self.cap(out.bytes, lost: out.lost), stderr = Self.cap(err.bytes, lost: err.lost)
        if !stdout.isEmpty { text += "\nstdout:\n" + stdout }
        if !stderr.isEmpty { text += "\nstderr:\n" + stderr }
        if stdout.isEmpty, stderr.isEmpty { text += run.out.total + run.err.total == 0 ? "\n(no output)" : "\n(no new output)" }
        return text
    }

    /// The first `headBytes` and the last `tailBytes` of a stream, with a marker for what is left out.
    package static func cap(_ bytes: Data, lost: Int = 0) -> String {
        let limit = headBytes + tailBytes
        if bytes.count <= limit {
            let text = String(decoding: bytes, as: UTF8.self)
            return lost > 0 ? "[\(lost) bytes cut]\n" + text : text
        }
        let cut = lost + bytes.count - limit
        let head = String(decoding: bytes.prefix(headBytes), as: UTF8.self)
        let tail = String(decoding: bytes.suffix(tailBytes), as: UTF8.self)
        return head + "\n[\(cut) bytes cut]\n" + tail
    }

    // MARK: Helpers

    private func find(_ arguments: [String: Any], device: String) -> Result<Run, RemoteFailure> {
        guard let id = arguments["id"] as? String, !id.isEmpty else { return .failure(.invalid("id is required")) }
        lock.lock()
        defer { lock.unlock() }
        prune()
        guard let run = runs[device]?[id] else {
            return .failure(RemoteFailure(status: 404, code: "not_found", message: "no command with id \(id) is known here. It may have ended more than an hour ago."))
        }
        return .success(run)
    }

    /// Drops runs that ended more than `retention` ago. Called with `lock` held.
    private func prune() {
        let limit = now().addingTimeInterval(-Self.retention)
        for (device, byID) in runs {
            let kept = byID.filter { ($0.value.ended ?? .distantFuture) > limit }
            runs[device] = kept.isEmpty ? nil : kept
        }
    }

    private static func seconds(_ value: Any?, default fallback: Int, range: ClosedRange<Int>) -> Int {
        let raw = (value as? Int) ?? (value as? Double).map { Int($0) } ?? fallback
        return min(max(raw, range.lowerBound), range.upperBound)
    }

    private static func resolveFolder(_ value: Any?) -> Result<String, RemoteFailure> {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let raw = value as? String, !raw.isEmpty else { return .success(home) }
        let path: String
        if raw == "~" { path = home } else if raw.hasPrefix("~/") { path = home + "/" + raw.dropFirst(2) } else { path = raw }
        guard path.hasPrefix("/") else { return .failure(.invalid("cwd must be an absolute path or start with ~/")) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            return .failure(.invalid("cwd \(path) is not a folder on this Mac"))
        }
        return .success(path)
    }

    // MARK: Definitions

    package static var definitions: [[String: Any]] {
        func schema(_ properties: [String: Any], required: [String]) -> [String: Any] {
            ["type": "object", "properties": properties, "required": required]
        }
        let wait: [String: Any] = ["type": "integer", "description": "Seconds to wait for the command to end or print something, 0 to \(maxWait). Default \(defaultWait)."]
        return [
            [
                "name": shellRunName,
                "description": "Runs a shell command on this Mac as its user, with no approval. Stdin is empty, so a command that asks a question fails. Returns the exit code, stdout and stderr. A command that is still running after wait_seconds keeps running under an id: read more with shell_output and stop it with shell_stop. Each stream keeps its first \(headBytes / 1024) KiB and last \(tailBytes / 1024) KiB.",
                "inputSchema": schema([
                    "command": ["type": "string", "description": "The command line, run with the user's shell."],
                    "cwd": ["type": "string", "description": "The folder to run in: an absolute path or one starting with ~/. Default: the home folder."],
                    "timeout_seconds": ["type": "integer", "description": "Stops the command after this many seconds. Default \(defaultTimeout)."],
                    "wait_seconds": wait,
                    "run_id": ["type": "string", "description": "Set by IronPet. Leave it out."],
                ], required: ["command"]),
            ],
            [
                "name": shellOutputName,
                "description": "Reads the output of a command started with shell_run that is still running or ended. Returns only what is new since the last read, or everything kept with from_start. Waits up to wait_seconds for new output or the end.",
                "inputSchema": schema([
                    "id": ["type": "string", "description": "The id shell_run gave."],
                    "wait_seconds": wait,
                    "from_start": ["type": "boolean", "description": "Return all the output kept from the start. Default false."],
                ], required: ["id"]),
            ],
            [
                "name": shellStopName,
                "description": "Stops a command started with shell_run, and the processes it started. Sends SIGTERM and SIGKILL after \(Int(defaultGrace)) seconds. Returns the output not read yet.",
                "inputSchema": schema(["id": ["type": "string", "description": "The id shell_run gave."]], required: ["id"]),
            ],
        ]
    }
}
