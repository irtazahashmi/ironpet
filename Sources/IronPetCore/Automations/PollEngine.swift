import Foundation
import JMESPath
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The parts of agent-trigger's poll engine that ironpet needs: run a command with a timeout and an output cap,
/// pull items out of the output, remember which ones were seen, and filter them. Nothing here talks to
/// agent-trigger or reads its files.

package struct CommandResult: Equatable {
    package init(
        code: Int32? = nil,
        stdout: String = "",
        stderr: String = "",
        truncated: Bool = false,
        timedOut: Bool = false,
        spawnError: String? = nil
    ) {
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
        self.truncated = truncated
        self.timedOut = timedOut
        self.spawnError = spawnError
    }

    package var code: Int32?
    package var stdout = ""
    package var stderr = ""
    package var truncated = false
    package var timedOut = false
    package var spawnError: String?

    package var ok: Bool { spawnError == nil && !timedOut && code == 0 }

    /// Short text for history and bubbles.
    package var summary: String {
        if let spawnError { return spawnError }
        if timedOut { return "timed out" }
        let out = (stdout.isEmpty ? stderr : stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        let head = code == 0 ? "" : "exit \(code ?? -1)" + (out.isEmpty ? "" : ": ")
        return head + String(out.prefix(300))
    }
}

package enum CommandRunner {
    package static let maxOutput = 256 * 1024

    /// Runs `command` in the platform's shell (`/bin/sh -c`, or `cmd.exe /d /s /c` on Windows), killing it when it runs past `timeout` or prints more than `maxOutput` bytes.
    package static func run(shell command: String, spawner: ProcessSpawner, timeout: TimeInterval, environment: [String: String]? = nil,
                    stdin: Data? = nil, maxBytes: Int = maxOutput) async -> CommandResult {
        let shell = ProcessSpec.shellInvocation(command)
        return await run(executable: shell.executable, arguments: shell.arguments, spawner: spawner, timeout: timeout, environment: environment,
                  stdin: stdin, maxBytes: maxBytes)
    }

    package static func run(executable: String, arguments: [String], spawner: ProcessSpawner, timeout: TimeInterval,
                    environment: [String: String]? = nil, stdin: Data? = nil, maxBytes: Int = maxOutput) async -> CommandResult {
        await withCheckedContinuation { continuation in
            // A dedicated thread, not `DispatchQueue.global()`. The run blocks for up to `timeout`, and a full global pool
            // would also leave the run's own readers and its killer without a worker.
            let thread = Thread {
                continuation.resume(returning: runBlocking(executable: executable, arguments: arguments, spawner: spawner, timeout: timeout,
                                                           environment: environment, stdin: stdin, maxBytes: maxBytes))
            }
            thread.stackSize = 512 * 1024
            thread.name = "ironpet.command"
            thread.start()
        }
    }

    /// SIGTERM to the process group, then SIGKILL this long after if anything is left.
    package static let killGrace: TimeInterval = 1
    /// After SIGKILL, how long to wait for the exit to be observed and the pipes to close before giving up on both.
    package static let reapGrace: TimeInterval = 2

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// Reads one pipe to its end on its own thread. It polls, so `stop()` ends it even when a process that outlived
    /// its parent still holds the write end open.
    private final class PipeReader: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var stopped = false
        private var overflowed = false
        private let group = DispatchGroup()
        private let handle: FileHandle?

        init(_ handle: FileHandle?, maxBytes: Int, onOverflow: @escaping @Sendable () -> Void) {
            self.handle = handle
            guard let handle else { return }
            group.enter()
            let thread = Thread { [self] in
                defer { group.leave() }
#if os(Windows)
                // Windows has no poll(). A read on the pipe blocks until data or the end of the pipe, and a process kill closes
                // the pipe, so the runner's kill path ends the read. A child that outlives the shell and keeps the pipe open leaves
                // this thread parked, and `wait(until:)` times out on it like it does for the polling reader.
                while !isStopped {
                    guard let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty else { break }
                    let tooMuch = lock.withLock { () -> Bool in
                        let room = maxBytes - data.count
                        data.append(chunk.prefix(max(0, room)))
                        if chunk.count > room { overflowed = true }
                        return chunk.count > room
                    }
                    if tooMuch { onOverflow(); break }
                }
#else
                let fd = handle.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: 16 * 1024)
                while !isStopped {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&descriptor, 1, 100)
                    if ready < 0 { if errno == EINTR { continue } else { break } }
                    if ready == 0 { continue }
                    let count = read(fd, &buffer, buffer.count)
                    if count < 0 { if errno == EINTR || errno == EAGAIN { continue } else { break } }
                    if count == 0 { break }
                    let tooMuch = lock.withLock { () -> Bool in
                        let room = maxBytes - data.count
                        data.append(contentsOf: buffer.prefix(min(count, max(0, room))))
                        if count > room { overflowed = true }
                        return count > room
                    }
                    if tooMuch { onOverflow(); break }
                }
#endif
            }
            thread.stackSize = 128 * 1024
            thread.name = "ironpet.pipe"
            thread.start()
        }

        private var isStopped: Bool { lock.withLock { stopped } }
        func stop() { lock.withLock { stopped = true } }
        /// True when the pipe reached its end (or the reader stopped) before `deadline`.
        func wait(until deadline: DispatchTime) -> Bool { group.wait(timeout: deadline) == .success }
        var collected: Data { lock.withLock { data } }
        var didOverflow: Bool { lock.withLock { overflowed } }
    }

    /// Runs the process and returns by `timeout`, plus the kill and reap grace at most. The whole process group gets
    /// SIGTERM, then SIGKILL, so a command that ignores SIGTERM or leaves a child holding the pipes cannot keep the
    /// call, or the thread that made it, waiting. Nothing here uses the global dispatch pool.
    package static func runBlocking(executable: String, arguments: [String], spawner: ProcessSpawner, timeout: TimeInterval,
                            environment: [String: String]?, stdin: Data?, maxBytes: Int) -> CommandResult {
        var result = CommandResult()
        let process: RunningProcess
        do {
            process = try spawner.spawn(ProcessSpec(executable: executable, arguments: arguments, environment: environment,
                                                    input: stdin == nil ? .null : .pipe))
        } catch {
            result.spawnError = error.localizedDescription
            return result
        }
        let wake = DispatchSemaphore(value: 0)
        let overflow = Flag()
        process.whenExited { _ in wake.signal() }
        let onOverflow: @Sendable () -> Void = { overflow.set(); wake.signal() }
        let out = PipeReader(process.output, maxBytes: maxBytes, onOverflow: onOverflow)
        let err = PipeReader(process.error, maxBytes: maxBytes, onOverflow: onOverflow)
        if let stdin, let input = process.input {
            let writer = Thread {
                try? input.write(contentsOf: stdin)
                try? input.close()
            }
            writer.stackSize = 128 * 1024
            writer.start()
        }

        let deadline = DispatchTime.now() + max(0, timeout)
        var timedOut = false
        while !overflow.isSet, process.exit == nil {
            if wake.wait(timeout: deadline) == .timedOut { timedOut = true }
            if timedOut { break }
        }
        // The process is gone. A child it left behind can still hold the pipes open, which is also a timeout.
        if !timedOut, !overflow.isSet, !(out.wait(until: deadline) && err.wait(until: deadline)) { timedOut = true }
        if timedOut || overflow.isSet { killGroup(process, readers: [out, err]) }
        out.stop()
        err.stop()
        result.stdout = String(decoding: out.collected, as: UTF8.self)
        result.stderr = String(decoding: err.collected, as: UTF8.self)
        result.truncated = overflow.isSet || out.didOverflow || err.didOverflow
        result.timedOut = timedOut
        result.code = process.exit?.status
        return result
    }

    /// SIGTERM to the group, SIGKILL to the group after `killGrace`, then waits up to `reapGrace` for the exit and the
    /// pipes. Returns without either when they do not come.
    private static func killGroup(_ process: RunningProcess, readers: [PipeReader]) {
        func settled(within seconds: TimeInterval) -> Bool {
            let limit = DispatchTime.now() + seconds
            let gone = DispatchSemaphore(value: 0)
            if process.exit == nil { process.whenExited { _ in gone.signal() } } else { gone.signal() }
            guard gone.wait(timeout: limit) == .success else { return false }
            return readers.allSatisfy { $0.wait(until: limit) }
        }
        process.signalGroup(SIGTERM)
        if process.isRunning { process.terminate() }
        if settled(within: killGrace) { return }
        process.signalGroup(SIGKILL)
        _ = settled(within: reapGrace)
    }

    /// `PATH` as the user's login shell has it, so `gh`, `jq` and friends are found.
    package static func defaultEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = LoginShell.path
        return env
    }
}

// MARK: - JMESPath

/// Item extraction uses JMESPath (the pure-Swift jmespath.swift package), run inside the app. No jq, no extra process.
/// Filters replace agent-trigger's `where`: `[?conclusion=='failure']`, `[?contains(['open', 'new'], state)]`,
/// `[?starts_with(title, 'fix')]`. JMESPath has no regular expressions, so those cannot be expressed.
package enum JMES {
    package struct Failure: Error, LocalizedError {
        package init(message: String) {
            self.message = message
        }

        package let message: String
        package var errorDescription: String? { message }
    }

    /// Whether `expression` parses, with the parser's message when it does not.
    package static func check(_ expression: String) -> String? {
        do { _ = try JMESExpression.compile(expression); return nil } catch { return "\(error)" }
    }

    /// Runs `expression` over JSON text. Nil for a JSON null or no match. The library reads the text itself, because
    /// values from `JSONSerialization` (`NSNumber`) do not compare as numbers in a filter.
    package static func search(_ expression: String, json: String) throws -> Any? {
        do {
            let result = try JMESExpression.compile(expression).search(json: json)
            return result is NSNull ? nil : result
        } catch {
            throw Failure(message: "JMESPath `\(expression)`: \(error)")
        }
    }

    /// Runs `expression` over a value the library produced earlier (an item from `search(_:json:)`).
    package static func search(_ expression: String, in object: Any) throws -> Any? {
        do {
            let result = try JMESExpression.compile(expression).search(object: object)
            return result is NSNull ? nil : result
        } catch {
            throw Failure(message: "JMESPath `\(expression)`: \(error)")
        }
    }
}

// MARK: - Items

package struct PollItem {
    package init(id: String, version: String, value: [String: Any]) {
        self.id = id
        self.version = version
        self.value = value
    }

    package var id: String
    package var version: String
    package var value: [String: Any]
}

package enum PollExtractor {
    package struct Failure: Error, LocalizedError {
        package init(message: String) {
            self.message = message
        }

        package let message: String
        package var errorDescription: String? { message }
    }

    /// Items in the output for a poll trigger.
    package static func items(from result: CommandResult, trigger t: Automation.Trigger) throws -> [PollItem] {
        switch t.mode ?? "json" {
        case "lines":
            return result.stdout.split(whereSeparator: \.isNewline).map { line in
                let text = String(line).trimmingCharacters(in: .whitespaces)
                return PollItem(id: text, version: "", value: ["line": text, "title": text, "id": text])
            }.filter { !$0.id.isEmpty }
        case "text":
            let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [PollItem(id: "text", version: text, value: ["text": text, "title": String(text.prefix(120))])]
        case "exit_code":
            let code = Int(result.code ?? -1)
            return [PollItem(id: "exit_code", version: String(code), value: ["exit_code": code, "title": "exit \(code)", "output": String(result.stdout.prefix(500))])]
        default:
            return try jsonItems(result.stdout, trigger: t)
        }
    }

    private static func jsonItems(_ text: String, trigger t: Automation.Trigger) throws -> [PollItem] {
        guard (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil else {
            throw Failure(message: "the output is not JSON")
        }
        // An array result is the list of items. Any other result is one item.
        let found = try JMES.search(t.items ?? "@", json: text)
        let values: [Any] = (found as? [Any]) ?? found.map { [$0] } ?? []
        return try values.map { value in
            let dict: [String: Any] = (value as? [String: Any]) ?? ["value": value, "title": "\(value)"]
            let id = try expression(t.id, on: dict) ?? defaultID(dict)
            let version = try expression(t.version, on: dict) ?? ""
            return PollItem(id: id, version: version, value: dict)
        }
    }

    private static func expression(_ expr: String?, on item: [String: Any]) throws -> String? {
        guard let expr, !expr.isEmpty, let value = try JMES.search(expr, in: item) else { return nil }
        return stringify(value)
    }

    /// Strings as they are, numbers and booleans plainly, everything else as sorted JSON.
    private static func stringify(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber {
            if n.isJSONBoolean { return n.boolValue ? "true" : "false" }
            return n.doubleValue == n.doubleValue.rounded() ? String(n.int64Value) : String(n.doubleValue)
        }
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    private static func defaultID(_ dict: [String: Any]) -> String {
        for key in ["id", "url", "number", "key", "name", "title"] {
            if let value = dict[key], !(value is NSNull) { return stringify(value) }
        }
        return stringify(dict)
    }
}
