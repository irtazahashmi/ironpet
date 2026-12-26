import Foundation
import IronPetKit

/// MCP over a local command: the server is a program that reads newline-delimited JSON-RPC on stdin and writes it on stdout. This runs
/// code on the Mac, so the caller must have the user's confirmation first. The store only records a command.
package final class MCPStdioClient: @unchecked Sendable { // `pending`, `buffer`, `stderrTail`, `exit` and `process` are touched only under `lock`.
    package struct Failure: LocalizedError, Equatable {
        package var message: String
        package init(message: String) { self.message = message }
        package var errorDescription: String? { message }
    }

    package static let initializeTimeout: TimeInterval = 20
    package static let requestTimeout: TimeInterval = 60
    package static let stderrLimit = 4_096

    /// The Windows variables a program needs to start. Windows names them without regard to case, and a shell such as Git Bash passes
    /// them on in upper case, so the lookup ignores case. The result uses the canonical spelling.
    package static func windowsSystemVariables(from source: [String: String]) -> [String: String] {
        var found: [String: String] = [:]
        let wanted = ["SystemRoot", "windir", "SystemDrive", "ComSpec", "PATHEXT", "TEMP", "TMP", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "USERNAME"]
        for name in wanted {
            if let value = source.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value { found[name] = value }
        }
        return found
    }

    /// The environment a command gets besides the user's own values. It holds no variable of IronPet's or the user's shell.
    package static func baseEnvironment(path: String = LoginShell.path, source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let home = source["HOME"] ?? NSHomeDirectory()
        var environment = ["PATH": path.isEmpty ? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin" : path, "HOME": home,
                           "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory()]
        if let user = source["USER"] { environment["USER"] = user }
        #if os(Windows)
        environment.merge(windowsSystemVariables(from: source)) { _, system in system }
        #endif
        return environment
    }

    /// The user's values over `base`. On Windows names match without regard to case, so `path` replaces `PATH` and no variable appears twice.
    package static func merged(_ base: [String: String], with user: [String: String]) -> [String: String] {
        var result = base
        #if os(Windows)
        for (name, value) in user {
            for existing in result.keys where existing.caseInsensitiveCompare(name) == .orderedSame { result.removeValue(forKey: existing) }
            result[name] = value
        }
        #else
        result.merge(user) { _, user in user }
        #endif
        return result
    }

    /// Text a command printed on stderr. PowerShell writes UTF-16, which shows as a NUL after each letter, so NULs are dropped.
    package static func text(fromStderr data: Data) -> String {
        String(decoding: data.filter { $0 != 0 }, as: UTF8.self)
    }

    /// `environment` is the user's values over `baseEnvironment`. A program name is looked up on the resulting PATH.
    package init(command: String, arguments: [String], environment: [String: String], spawner: ProcessSpawner = POSIXProcessSpawner(),
                 onToolsChanged: (@Sendable () -> Void)? = nil) {
        self.command = command
        self.arguments = arguments
        self.environment = Self.merged(Self.baseEnvironment(), with: environment)
        self.spawner = spawner
        self.onToolsChanged = onToolsChanged
    }

    private let command: String
    private let arguments: [String]
    private let environment: [String: String]
    private let spawner: ProcessSpawner
    private let onToolsChanged: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var process: RunningProcess?
    private var input: FileHandle?
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var buffer = Data()
    private var stderrTail = Data()
    private var exit: String?
    private var nextID = 1
    private var startTask: Task<Void, Error>?
    private var startFailed = false

    // MARK: Lifecycle

    /// Starts the command and runs `initialize`. Throws what the command printed on stderr when it exits first.
    package func start() async throws {
        // Every caller waits for the one start, so no request is written before `initialize` has answered.
        let task = lock.withLock { () -> Task<Void, Error> in
            if let startTask { return startTask }
            let created = Task { try await self.launch() }
            startTask = created
            return created
        }
        do { try await task.value } catch {
            lock.withLock { startFailed = true }
            throw error
        }
    }

    /// False once the command exited or failed to start, so a caller drops the client. A failed request does not make it false.
    package var isUsable: Bool { lock.withLock { exit == nil && !startFailed } }

    private func launch() async throws {
        let path = LoginShell.processPath(environment)
        guard let program = LoginShell.find(command, path: path) else {
            throw Failure(message: "The command \(command) was not found. Check its name and that it is installed.")
        }
        let spec = ProcessSpec(executable: program.path, arguments: arguments, environment: environment, input: .pipe)
        let running: RunningProcess
        do { running = try spawner.spawn(spec) } catch { throw Failure(message: "The command \(command) could not start: \(error.localizedDescription)") }
        lock.withLock { process = running; input = running.input }
        running.output?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            self?.receive(data)
        }
        running.error?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            self?.appendStderr(data)
        }
        running.whenExited { [weak self] result in
            // Let the readers drain what the command printed before it exited.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self?.exited(result) }
        }
        let result = try await send("initialize", ["protocolVersion": MCPHTTPClient.protocolVersion, "capabilities": [String: Any](),
                                                   "clientInfo": ["name": "IronPet", "version": "1"]], timeout: Self.initializeTimeout)
        if let error = result["error"] as? [String: Any], let message = error["message"] as? String {
            close()
            throw Failure(message: "The command \(command) refused to start: \(message)")
        }
        guard result["result"] is [String: Any] else {
            close()
            throw Failure(message: "The command \(command) did not answer like an MCP server.")
        }
        write(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    package func close() {
        let (running, handle) = lock.withLock { (process, input) }
        try? handle?.close()
        running?.terminate()
        failAll(Failure(message: "The command was stopped."))
    }

    // MARK: Calls

    package func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<50 {
            let result = try await request("tools/list", cursor.map { ["cursor": $0] } ?? [:])
            guard result["tools"] is [[String: Any]] else { throw Failure(message: "The command \(command) did not answer like an MCP server.") }
            tools += (result["tools"] as? [[String: Any]] ?? []).compactMap(MCPTool.init(json:))
            guard let next = result["nextCursor"] as? String, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return tools
    }

    package func callTool(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult {
        let result = try await request("tools/call", ["name": tool, "arguments": arguments])
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return MCPToolResult(text: text, isError: result["isError"] as? Bool == true)
    }

    package func request(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        try await start()
        let reply = try await send(method, params, timeout: Self.requestTimeout)
        if let error = reply["error"] as? [String: Any] { throw Failure(message: error["message"] as? String ?? "The command refused the request.") }
        return reply["result"] as? [String: Any] ?? [:]
    }

    // MARK: Wire

    private func send(_ method: String, _ params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let id = lock.withLock { () -> Int in defer { nextID += 1 }; return nextID }
        if let message = lock.withLock({ exit }) { throw Failure(message: message) }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.fail(id, Failure(message: "The command \(self?.command ?? "") did not answer within \(Int(timeout)) seconds.\(self?.stderrSuffix() ?? "")"))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { pending[id] = continuation }
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }
    }

    private func write(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        let handle = lock.withLock { input }
        try? handle?.write(contentsOf: data)
    }

    private func receive(_ data: Data) {
        var messages: [[String: Any]] = []
        lock.withLock {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.last == 0x0D { line.removeLast() }
                if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { messages.append(object) }
            }
        }
        for message in messages {
            if let method = message["method"] as? String {
                // A notification or a request from the server. IronPet answers none of its requests.
                if message["id"] == nil, method == "notifications/tools/list_changed" { onToolsChanged?() }
                else if let id = message["id"] {
                    write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
                }
                continue
            }
            guard let id = (message["id"] as? Int) ?? (message["id"] as? Double).map(Int.init),
                  let continuation = lock.withLock({ pending.removeValue(forKey: id) }) else { continue }
            continuation.resume(returning: message)
        }
    }

    private func fail(_ id: Int, _ failure: Failure) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(throwing: failure)
    }

    private func failAll(_ failure: Failure) {
        let waiting = lock.withLock { () -> [CheckedContinuation<[String: Any], Error>] in
            defer { pending = [:] }
            return Array(pending.values)
        }
        waiting.forEach { $0.resume(throwing: failure) }
    }

    private func appendStderr(_ data: Data) {
        lock.withLock {
            stderrTail.append(data)
            if stderrTail.count > Self.stderrLimit { stderrTail = Data(stderrTail.suffix(Self.stderrLimit)) }
        }
    }

    private func stderrSuffix() -> String {
        let text = Self.text(fromStderr: lock.withLock { stderrTail }).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : " It printed: \(text)"
    }

    private func exited(_ result: ProcessExit) {
        let message = "The command \(command) exited with status \(result.status)." + stderrSuffix()
        lock.withLock { exit = message }
        failAll(Failure(message: message))
    }
}
