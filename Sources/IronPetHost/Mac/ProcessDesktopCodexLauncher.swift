import Foundation
import IronPetCore

/// Starts the Codex CLI as a child process. The environment is cut to what Codex needs, and ironpet never opens Codex's own files.
package struct ProcessDesktopCodexLauncher: DesktopCodexLauncher {
    package init() {}

    package func findCodex() -> String? {
        let home = NSHomeDirectory()
        for directory in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin", "\(home)/.bun/bin"] {
            let path = directory + "/codex"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    package func run(_ arguments: [String]) async -> (status: Int32, output: String) {
        guard let codex = findCodex() else { return (-1, "") }
        let environment = Self.environment(codex: codex)
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: codex)
            process.arguments = arguments
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return (-1, "") }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }

    package func launch(arguments: [String]) throws -> DesktopCodexProcess {
        guard let codex = findCodex() else { throw DesktopProviderError(DesktopProviders.missingCodex) }
        return try ProcessDesktopCodex(codex: codex, arguments: arguments, environment: Self.environment(codex: codex), workdir: workdir)
    }

    /// Only these variables reach Codex, so a key in the app's environment does not.
    private static func environment(codex: String) -> [String: String] {
        let keep: Set<String> = ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "CODEX_HOME", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY"]
        var environment = ProcessInfo.processInfo.environment.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        let directory = (codex as NSString).deletingLastPathComponent
        let real = ((codex as NSString).resolvingSymlinksInPath as NSString).deletingLastPathComponent
        environment["PATH"] = [directory, real, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        return environment
    }

    package var workdir: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ironpet/desktop-codex")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.path
    }
}

/// A running `codex app-server`. Unchecked because `send` holds `lock` for its writes, and `buffer` is touched only by the stdout readability handler, which runs one call at a time.
package final class ProcessDesktopCodex: DesktopCodexProcess, @unchecked Sendable {
    package let lines: AsyncStream<String>
    private let process = Process()
    private let input = Pipe()
    private let lock = NSLock()

    package init(codex: String, arguments: [String], environment: [String: String], workdir: String) throws {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lines = stream
        process.executableURL = URL(fileURLWithPath: codex)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: workdir)
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var buffer = Data()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
                return
            }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                continuation.yield(String(decoding: line, as: UTF8.self))
            }
        }
        process.terminationHandler = { _ in continuation.finish() }
        try process.run()
    }

    package func send(_ line: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    package func terminate() {
        if process.isRunning { process.terminate() }
    }
}
