import Foundation
import IronPetCore
import IronPetKit

/// What `ironpet-speech` answered with an error: a code (`not_set_up`, `unsupported`, `bad_request`, `busy`, `cancelled`, `failed`) and
/// a sentence for the person.
package struct SpeechHelperError: Error, LocalizedError, Equatable {
    package init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    package var code: String
    package var message: String
    package var errorDescription: String? { message }
}

/// One conversation with the helper: a request goes out as a line of JSON and the answer comes back with the same id. Tests replace it
/// with a fake that answers from a script, so no helper program runs.
package protocol SpeechHelperTransport: Sendable {
    /// Sends `op` with `fields` and returns the `result` object. `progress` gets each `progress` line a download sends before it.
    /// Throws `SpeechHelperError` for an error answer and when the helper cannot start or ends before it answers.
    func request(_ op: String, _ fields: [String: Any], progress: (@Sendable ([String: Any]) -> Void)?) async throws -> [String: Any]
    /// Ends the helper. A later request starts it again.
    func shutdown()
}

extension SpeechHelperTransport {
    package func request(_ op: String, _ fields: [String: Any] = [:]) async throws -> [String: Any] {
        try await request(op, fields, progress: nil)
    }
}

/// The helper program `ironpet-speech`, started on the first request, restarted by the next request after it ends, and stopped with the
/// host. Requests and answers are lines of JSON on its stdin and stdout (`docs/protocol.md`, "Speech helper"). It runs only while the
/// host needs it: the helper unloads its models after ten idle minutes, and it exits on its own when this process closes its stdin.
package final class SpeechHelper: SpeechHelperTransport, @unchecked Sendable {
    /// The file name of the helper on this platform.
    package static var fileName: String {
        #if os(Windows)
        return "ironpet-speech.exe"
        #else
        return "ironpet-speech"
        #endif
    }

    /// `IRONPET_SPEECH_EXE` (a test or a custom install), else the helper beside the host's executable. Nil when neither exists.
    package static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                               executableFolder: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
                               fileManager: FileManager = .default) -> URL? {
        if let path = environment["IRONPET_SPEECH_EXE"], !path.isEmpty {
            return fileManager.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        guard let beside = executableFolder?.appendingPathComponent(fileName), fileManager.isExecutableFile(atPath: beside.path) else { return nil }
        return beside
    }

    private final class Pending {
        let continuation: CheckedContinuation<[String: Any], Error>
        let progress: (@Sendable ([String: Any]) -> Void)?
        init(_ continuation: CheckedContinuation<[String: Any], Error>, _ progress: (@Sendable ([String: Any]) -> Void)?) {
            self.continuation = continuation
            self.progress = progress
        }
    }

    private let spawner: ProcessSpawner
    private let locate: () -> URL?
    private let dataFolder: URL
    private let lock = NSLock()
    private var process: RunningProcess?
    private var input: FileHandle?
    private var generation = 0
    private var nextID = 1
    private var pending: [Int: Pending] = [:]

    package init(spawner: ProcessSpawner, dataFolder: URL = Paths.root, locate: @escaping () -> URL? = { SpeechHelper.locate() }) {
        self.spawner = spawner
        self.dataFolder = dataFolder
        self.locate = locate
    }

    /// Whether a helper program exists on this computer.
    package var isAvailable: Bool { locate() != nil }

    package func request(_ op: String, _ fields: [String: Any], progress: (@Sendable ([String: Any]) -> Void)?) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let id = nextID
            nextID += 1
            do {
                let handle = try startedLocked()
                var body = fields
                body["id"] = id
                body["op"] = op
                var line = try JSONSerialization.data(withJSONObject: body)
                line.append(0x0A)
                pending[id] = Pending(continuation, progress)
                do {
                    try handle.write(contentsOf: line)
                } catch {
                    pending[id] = nil
                    lock.unlock()
                    continuation.resume(throwing: SpeechHelperError(code: "failed", message: "The speech helper did not take the request: \(error.localizedDescription)"))
                    return
                }
                lock.unlock()
            } catch {
                lock.unlock()
                continuation.resume(throwing: error)
            }
        }
    }

    package func shutdown() {
        lock.lock()
        let running = process
        let handle = input
        process = nil
        input = nil
        generation += 1
        let waiting = pending
        pending = [:]
        lock.unlock()
        try? handle?.close()
        running?.terminate()
        for item in waiting.values { item.continuation.resume(throwing: SpeechHelperError(code: "failed", message: "The speech helper was stopped.")) }
    }

    /// The input of the running helper, starting one when none runs. Call with the lock held.
    private func startedLocked() throws -> FileHandle {
        if let input, process?.exit == nil { return input }
        guard let executable = locate() else {
            throw SpeechHelperError(code: "unsupported", message: "On-device speech is not available on this computer: the speech helper is not installed.")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["IRONPET_ROOT"] = dataFolder.path
        let spec = ProcessSpec(executable: executable.path, arguments: [], environment: environment, input: .pipe, output: .pipe, error: .null)
        let started: RunningProcess
        do {
            started = try spawner.spawn(spec)
        } catch {
            throw SpeechHelperError(code: "failed", message: "The speech helper could not start: \(error.localizedDescription)")
        }
        guard let stdin = started.input, let stdout = started.output else {
            started.terminate()
            throw SpeechHelperError(code: "failed", message: "The speech helper has no pipes.")
        }
        generation += 1
        let mine = generation
        process = started
        input = stdin
        let thread = Thread { [weak self] in self?.read(stdout, generation: mine) }
        thread.name = "ironpet.speech-helper.reader"
        thread.start()
        return stdin
    }

    private func read(_ output: FileHandle, generation mine: Int) {
        var buffer = Data()
        while true {
            let chunk = output.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                handle(line: Data(line))
            }
        }
        ended(generation: mine)
    }

    private func handle(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? Int else { return }
        lock.lock()
        let item = pending[id]
        let isFinal = object["progress"] == nil
        if isFinal { pending[id] = nil }
        lock.unlock()
        guard let item else { return }
        if let progress = object["progress"] as? [String: Any] {
            item.progress?(progress)
        } else if let error = object["error"] as? [String: Any] {
            item.continuation.resume(throwing: SpeechHelperError(code: error["code"] as? String ?? "failed", message: error["message"] as? String ?? "The speech helper failed."))
        } else {
            item.continuation.resume(returning: object["result"] as? [String: Any] ?? [:])
        }
    }

    /// The helper's stdout closed. Whatever still waits for an answer will not get one.
    private func ended(generation mine: Int) {
        lock.lock()
        guard generation == mine else {
            lock.unlock()
            return
        }
        process = nil
        input = nil
        let waiting = pending
        pending = [:]
        lock.unlock()
        for item in waiting.values { item.continuation.resume(throwing: SpeechHelperError(code: "failed", message: "The speech helper stopped. It starts again with the next request.")) }
    }
}
