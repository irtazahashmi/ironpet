import Foundation
import IronPetCore

/// A `ProcessSpawner` on Foundation's `Process`, for Windows, where `posix_spawn` does not exist. It has no process groups: `terminate`
/// ends the process itself, and `signalGroup` does the same, so a child the agent started can outlive it.
package struct FoundationProcessSpawner: ProcessSpawner {
    package init() {}

    package struct SpawnError: Error, LocalizedError {
        package let message: String
        package var errorDescription: String? { message }
    }

    package func shell(command: String, environment: [String: String]?) throws -> RunningProcess {
        try spawn(.shell(command, environment: environment))
    }

    package func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executable)
        process.arguments = spec.arguments
        if let environment = spec.environment { process.environment = environment }
        if let directory = spec.directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let input = spec.input == .pipe ? Pipe() : nil
        let output = spec.output == .pipe ? Pipe() : nil
        let error = spec.error == .pipe ? Pipe() : nil
        process.standardInput = input ?? FileHandle.nullDevice
        process.standardOutput = output ?? FileHandle.nullDevice
        switch spec.error {
        case .pipe: process.standardError = error
        case .null: process.standardError = FileHandle.nullDevice
        case .mergedIntoOutput: process.standardError = output ?? FileHandle.nullDevice
        }
        let running = FoundationProcess(process: process, input: input?.fileHandleForWriting, output: output?.fileHandleForReading,
                                        error: error?.fileHandleForReading)
        process.terminationHandler = { [running] process in running.finish(process) }
        do {
            try process.run()
        } catch {
            throw SpawnError(message: "cannot run \(spec.executable): \(error.localizedDescription)")
        }
        // The child holds its own copies of these ends. Closing ours lets the reader see end of file when the child exits.
        try? input?.fileHandleForReading.close()
        try? output?.fileHandleForWriting.close()
        try? error?.fileHandleForWriting.close()
        return running
    }
}

final class FoundationProcess: RunningProcess, @unchecked Sendable { // `result` and `handlers` are read and written only under `lock`.
    private let process: Process
    let input: FileHandle?
    let output: FileHandle?
    let error: FileHandle?
    private let lock = NSCondition()
    private var result: ProcessExit?
    private var handlers: [@Sendable (ProcessExit) -> Void] = []

    init(process: Process, input: FileHandle?, output: FileHandle?, error: FileHandle?) {
        self.process = process
        self.input = input
        self.output = output
        self.error = error
    }

    var pid: Int32 { process.processIdentifier }

    var exit: ProcessExit? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    func finish(_ process: Process) {
        let exit: ProcessExit = process.terminationReason == .uncaughtSignal ? .signal(process.terminationStatus) : .code(process.terminationStatus)
        lock.lock()
        result = exit
        let waiting = handlers
        handlers = []
        lock.broadcast()
        lock.unlock()
        for handler in waiting { handler(exit) }
    }

    func whenExited(_ handler: @escaping @Sendable (ProcessExit) -> Void) {
        lock.lock()
        if let result {
            lock.unlock()
            handler(result)
        } else {
            handlers.append(handler)
            lock.unlock()
        }
    }

    func terminate() {
        guard exit == nil else { return }
        process.terminate()
    }

    func signalGroup(_ signal: Int32) { terminate() }

    func waitUntilExit() {
        lock.lock()
        while result == nil { lock.wait() }
        lock.unlock()
    }
}
