import Foundation

/// A running `codex app-server`: JSON-RPC, one object per line, over stdio. The Mac one wraps `Process`. A test uses a fake.
package protocol DesktopCodexProcess: Sendable {
    /// What the server wrote to stdout, one line at a time. Finishes when the process exits.
    var lines: AsyncStream<String> { get }
    func send(_ line: String) throws
    func terminate()
}

/// Finds and starts the Codex CLI. It never reads Codex's own files: the sign-in is Codex's, and the app only asks `account/read`.
package protocol DesktopCodexLauncher: Sendable {
    /// The path of the `codex` executable, or nil when it is not installed.
    func findCodex() -> String?
    /// An empty folder the threads run in, so Codex's working directory holds none of the user's files.
    var workdir: String { get }
    /// Runs `codex <arguments>` to the end and returns its exit status and standard output.
    func run(_ arguments: [String]) async -> (status: Int32, output: String)
    func launch(arguments: [String]) throws -> DesktopCodexProcess
}

/// How ironpet starts Codex: with every tool that could act outside the desktop tools turned off.
package enum DesktopCodexLaunch {
    /// Codex features that are turned off when this version of Codex lists them.
    package static let disabledFeatures = [
        "shell_tool", "unified_exec", "apps", "plugins", "browser_use", "browser_use_external", "computer_use", "in_app_browser",
        "image_generation", "view_image", "multi_agent", "multi_agent_v2", "memories", "hooks", "goals", "sleep_tool", "tool_suggest",
        "web_search_request", "web_search_cached", "standalone_web_search", "skill_mcp_dependency_install", "request_permissions_tool",
    ]
    /// The only kinds of step Codex may take. Anything else (a command, a file change, a web search) ends the request.
    package static let allowedItems: Set<String> = ["userMessage", "agentMessage", "reasoning", "plan", "dynamicToolCall", "contextCompaction"]

    /// `app-server` with each listed feature disabled and web search off. The features come from `codex features list`.
    package static func arguments(featuresOutput: String) throws -> [String] {
        let present = Set(featuresOutput.split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) })
        guard present.contains("shell_tool") else { throw DesktopProviderError("This Codex CLI cannot turn off its shell tool. Update Codex.") }
        var arguments = ["app-server"]
        for feature in disabledFeatures where present.contains(feature) { arguments += ["--disable", feature] }
        arguments += ["-c", "web_search=\"disabled\""]
        return arguments
    }

    /// Adds `-c mcp_servers.<name>.enabled=false` for every MCP server in the `codex mcp list --json` output.
    package static func disablingMCPServers(_ arguments: [String], listOutput: String, status: Int32) throws -> [String] {
        guard status == 0, let list = (try? JSONSerialization.jsonObject(with: Data(listOutput.utf8))) as? [[String: Any]] else {
            throw DesktopProviderError("Could not list the Codex MCP servers to turn them off.")
        }
        var result = arguments
        for server in list {
            guard let name = server["name"] as? String, !name.isEmpty,
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
                throw DesktopProviderError("A Codex MCP server has a name ironpet cannot turn off.")
            }
            result += ["-c", "mcp_servers.\(name).enabled=false"]
        }
        return result
    }
}

/// One JSON-RPC message from Codex.
package struct DesktopCodexMessage: @unchecked Sendable {
    package var json: [String: Any]

    package var method: String { json["method"] as? String ?? "" }
    package var params: [String: Any] { json["params"] as? [String: Any] ?? [:] }
    /// Set on a request that expects an answer.
    package var id: Any? { json["id"] }
    package var isRequest: Bool { id != nil && !method.isEmpty }
}

/// The one long-lived `codex app-server` the ChatGPT plan uses. It starts on the first request and stays for the next ones, so only
/// the first pays for the launch. Each request is an ephemeral, read-only thread whose only tools are the desktop tools.
package actor DesktopCodexServer {
    private let launcher: DesktopCodexLauncher
    private var process: DesktopCodexProcess?
    private var starting: Task<Void, Error>?
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var inbox: AsyncStream<DesktopCodexMessage>.Continuation?
    private var iterator: AsyncStream<DesktopCodexMessage>.AsyncIterator?
    private var generation = 0
    private var launches = 0
    private var threadID: String?
    private var turnID: String?
    /// The tool calls Codex waits on, by the call id the loop knows, each with the id of Codex's request.
    private var unanswered: [String: (id: Any, name: String)] = [:]

    /// Looked up on each call, so a Codex installed after the app started is found.
    package nonisolated var isInstalled: Bool { launcher.findCodex() != nil }
    package static let exited = "ironpet/exited"

    package init(launcher: DesktopCodexLauncher) {
        self.launcher = launcher
    }

    // MARK: Start

    /// Starts the app-server if it is not running, and checks that Codex is signed in with ChatGPT.
    package func start() async throws {
        if let starting { return try await starting.value }
        let task = Task { try await self.launch() }
        starting = task
        do { try await task.value } catch {
            starting = nil
            process?.terminate()
            process = nil
            throw error
        }
    }

    private func launch() async throws {
        guard launcher.findCodex() != nil else { throw DesktopProviderError(DesktopProviders.missingCodex) }
        let features = await launcher.run(["features", "list"])
        var arguments = try DesktopCodexLaunch.arguments(featuresOutput: features.output)
        let mcp = await launcher.run(Array(arguments.dropFirst()) + ["mcp", "list", "--json"])
        arguments = try DesktopCodexLaunch.disablingMCPServers(arguments, listOutput: mcp.output, status: mcp.status)
        let process = try launcher.launch(arguments: arguments)
        self.process = process
        launches += 1
        let launchNumber = launches
        Task { [weak self] in
            for await line in process.lines { await self?.received(line) }
            await self?.exited(launch: launchNumber)
        }
        _ = try await request("initialize", ["clientInfo": ["name": "ironpet", "title": "ironpet", "version": "1"],
                                              "capabilities": ["experimentalApi": true]])
        try send(["method": "initialized"])
        let account = try await request("account/read", [:])
        if account["account"] == nil || account["account"] is NSNull {
            throw DesktopProviderError("The Codex CLI is not signed in. Run codex login in Terminal and choose ChatGPT, then try again.")
        }
    }

    // MARK: Wire

    private func send(_ object: [String: Any]) throws {
        guard let process else { throw DesktopProviderError("The Codex CLI is not running.") }
        let data = try JSONSerialization.data(withJSONObject: object)
        try process.send(String(decoding: data, as: UTF8.self))
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        let process = self.process
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            do {
                guard process != nil else { throw DesktopProviderError("The Codex CLI is not running.") }
                try send(["method": method, "id": id, "params": params])
            } catch {
                waiting.removeValue(forKey: id)
                continuation.resume(throwing: error)
            }
        }
    }

    private func received(_ line: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
        let message = DesktopCodexMessage(json: object)
        if !message.method.isEmpty {
            // Another thread's messages belong to a request that already ended.
            if let thread = message.params["threadId"] as? String, let current = threadID, thread != current {
                if message.isRequest { replyError(message.id, "not supported by ironpet") }
                return
            }
            if let inbox { inbox.yield(message) } else if message.isRequest { replyError(message.id, "not supported by ironpet") }
        } else if let id = object["id"] as? Int, let continuation = waiting.removeValue(forKey: id) {
            if let error = object["error"] as? [String: Any] {
                continuation.resume(throwing: DesktopProviderError("Codex: \(error["message"] as? String ?? "error")"))
            } else {
                continuation.resume(returning: object["result"] as? [String: Any] ?? [:])
            }
        }
    }

    private func exited(launch: Int) {
        // A process that was already replaced (a failed start, a shutdown) must not clear its successor.
        guard launch == launches else { return }
        process = nil
        starting = nil
        unanswered = [:]
        for (_, continuation) in waiting { continuation.resume(throwing: DesktopProviderError("The Codex CLI stopped.")) }
        waiting = [:]
        inbox?.yield(DesktopCodexMessage(json: ["method": Self.exited]))
    }

    private func reply(_ id: Any?, result: [String: Any]) {
        try? send(["id": id ?? 0, "result": result])
    }

    private func replyError(_ id: Any?, _ message: String) {
        try? send(["id": id ?? 0, "error": ["code": -32601, "message": message]])
    }

    // MARK: A request

    /// Starts a thread for one request and returns its id. A request that was left half done is ended first.
    package func beginThread(model: String, instructions: String, tools: [DesktopToolDef]) async throws -> String {
        endThread()
        generation += 1
        let (stream, continuation) = AsyncStream<DesktopCodexMessage>.makeStream()
        inbox = continuation
        iterator = stream.makeAsyncIterator()
        var params: [String: Any] = [
            "baseInstructions": instructions,
            "sandbox": "read-only", "approvalPolicy": "never", "ephemeral": true,
            "dynamicTools": tools.map { ["type": "function", "name": $0.name, "description": $0.description, "inputSchema": $0.schema] as [String: Any] },
            "config": ["web_search": "disabled"], "serviceName": "ironpet", "cwd": launcher.workdir,
        ]
        if !model.isEmpty { params["model"] = model }
        let started = try await request("thread/start", params)
        guard let id = (started["thread"] as? [String: Any])?["id"] as? String else { throw DesktopProviderError("Codex returned no thread id.") }
        threadID = id
        return id
    }

    /// A picture as a data URL, JPEG when its first bytes say so, else PNG.
    static func dataURL(_ data: Data) -> String {
        let type = data.starts(with: [0xFF, 0xD8]) ? "image/jpeg" : "image/png"
        return "data:\(type);base64,\(data.base64EncodedString())"
    }

    /// Sends text as a turn of the thread and returns when Codex has accepted it.
    package func startTurn(_ text: String, images: [Data] = [], effort: String = "low") async throws {
        guard let threadID else { throw DesktopProviderError("There is no Codex thread.") }
        var input: [[String: Any]] = [["type": "text", "text": text, "text_elements": [Any]()]]
        for image in images { input.append(["type": "image", "url": Self.dataURL(image)]) }
        let turn = try await request("turn/start", ["threadId": threadID, "effort": effort, "input": input])
        turnID = (turn["turn"] as? [String: Any])?["id"] as? String
    }

    /// The next message of the thread, or nil when the thread ended or the task was cancelled.
    package func next() async -> DesktopCodexMessage? {
        guard var iterator else { return nil }
        let thread = generation
        self.iterator = nil
        let message = await iterator.next()
        // A thread that ended meanwhile keeps no iterator.
        if thread == generation { self.iterator = iterator }
        return message
    }

    /// Remembers that Codex waits for the answer to a tool call. `id` is the call id the loop uses.
    package func hold(callID: String, requestID: Any, name: String) { unanswered[callID] = (requestID, name) }

    package func isHolding(_ callID: String) -> Bool { unanswered[callID] != nil }

    package var holdsCalls: Bool { !unanswered.isEmpty }

    /// Answers a held tool call: what the call gave back, with the pictures as input images.
    package func answer(callID: String, text: String, images: [Data], success: Bool) {
        guard let held = unanswered.removeValue(forKey: callID) else { return }
        var items: [[String: Any]] = images.map { ["type": "inputImage", "imageUrl": Self.dataURL($0)] }
        items.append(["type": "inputText", "text": text])
        reply(held.id, result: ["success": success, "contentItems": items])
    }

    /// Answers a request that is not a desktop tool: an approval is cancelled, anything else is not supported.
    package func refuse(_ message: DesktopCodexMessage) {
        if message.method.hasSuffix("requestApproval") { reply(message.id, result: ["decision": "cancel"]) } else { replyError(message.id, "not supported by ironpet") }
    }

    /// Stops the turn that runs.
    package func interrupt() {
        guard let threadID, let turnID else { return }
        Task { [weak self] in _ = try? await self?.request("turn/interrupt", ["threadId": threadID, "turnId": turnID]) }
    }

    /// Ends the request: interrupts the turn, answers the calls Codex still waits on, and drops the thread's messages.
    package func endThread() {
        if threadID != nil, turnID != nil { interrupt() }
        for (callID, held) in unanswered {
            reply(held.id, result: ["success": false, "contentItems": [["type": "inputText", "text": "The request ended."]]])
            unanswered.removeValue(forKey: callID)
        }
        generation += 1
        inbox?.finish()
        inbox = nil
        iterator = nil
        threadID = nil
        turnID = nil
    }

    /// Stops the app-server.
    package func shutdown() {
        endThread()
        process?.terminate()
        process = nil
        starting = nil
    }
}

/// The desktop agent's model on the ChatGPT plan, through `codex app-server`. Codex keeps the conversation of a request in its own
/// thread, so each loop turn ends at the first tool call: the loop runs it and reads the screen, and the next turn answers that call
/// with the result and the new screen. The call's result goes to Codex only then, which is why it can see the screen it acts on.
package struct CodexDesktopProvider: DesktopModelProvider {
    package let model: String
    private let server: DesktopCodexServer
    private let reporter: DesktopUsageReporter?
    /// The level the task starts at (part BA): the `effort` of the first `turn/start`.
    private let effort: DesktopEffortLevel

    package init(model: String, server: DesktopCodexServer, reporter: DesktopUsageReporter? = nil, effort: DesktopEffortLevel = .low) {
        self.effort = effort
        self.model = model
        self.server = server
        self.reporter = reporter
    }

    /// A change goes with the next `turn/start`: calls inside one turn are answered with `answer`, which carries no effort.
    package var effortSupport: DesktopEffortSupport { .nextTurn }

    /// The `effort` of a `turn/start`: the level of the last change in the history, else the start level.
    package static func effort(in history: [DesktopMessage], start: DesktopEffortLevel) -> String {
        DesktopEffort.level(in: history, start: start).rawValue
    }

    package var name: String { model.isEmpty ? "ChatGPT plan" : "ChatGPT plan \(model)" }

    package var imageLimit: DesktopImageLimit { DesktopImageLimits.chatGPTPlan }

    /// The pictures of a screen block in the order the other providers send them: extras, then the tiles or the current one, then the region.
    static func pictures(of screen: DesktopScreenBlock) -> [DesktopPicture] { screen.sentPictures }

    package func warm() async { try? await server.start() }

    /// The Codex CLI reports no tokens to this loop, so each request is recorded with its model and time only.
    package func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                      run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let start = Date()
        defer { reporter?.report(provider: "chatgpt", model: model.isEmpty ? "ChatGPT plan" : model, duration: Date().timeIntervalSince(start), usage: DesktopUsage(), always: true) }
        return try await perform(history: history, screen: screen, system: system, tools: tools, run: run)
    }

    private func perform(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                         run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let start = Date()
        let names = Set(tools.map(\.name))
        return try await withTaskCancellationHandler {
            try await server.start()
            var headers: TimeInterval = 0
            if history.count <= 1 {
                guard case .user(let text)? = history.first else { throw DesktopProviderError("There is no request to send.") }
                _ = try await server.beginThread(
                    model: model,
                    instructions: "You are running inside ironpet through the Codex CLI. Use only the provided tools. Do not write commands as text.\n\n" + system,
                    tools: tools)
                try await server.startTurn(text + "\n\n" + screen.text, images: Self.pictures(of: screen).map(\.data), effort: effort.rawValue)
                headers = Date().timeIntervalSince(start)
            } else {
                guard case .results(let results, let note)? = history.last else { throw DesktopProviderError("Codex has no result to continue from.") }
                // Codex keeps its own thread: what it was sent stays in it, pictures included. Only the newest input is sent here,
                // so the stored-history rule of the other providers does not apply.
                let screenText = screen.text
                var answered = false
                for (index, result) in results.enumerated() {
                    guard await server.isHolding(result.call.id) else { continue }
                    var images: [Data] = []
                    var text = result.outcome.text
                    if index == results.count - 1 {
                        if !note.isEmpty { text += "\n\n" + note }
                        text += "\n\n" + screenText
                        images += Self.pictures(of: screen).map(\.data)
                    }
                    if let image = result.outcome.image { images.append(image) }
                    await server.answer(callID: result.call.id, text: text, images: images, success: !result.outcome.isError)
                    answered = true
                }
                if !answered {
                    try await server.startTurn("Continue. The screen now:\n" + screenText, images: Self.pictures(of: screen).map(\.data),
                                               effort: Self.effort(in: history, start: effort))
                }
            }
            headers = max(headers, 0)
            var text = ""
            while let message = await server.next() {
                try Task.checkCancellation()
                let params = message.params
                if message.method == DesktopCodexServer.exited { throw DesktopProviderError("The Codex CLI stopped in the middle of the request.") }
                if message.isRequest {
                    guard message.method == "item/tool/call", let tool = params["tool"] as? String, names.contains(tool), let id = message.id else {
                        await server.refuse(message)
                        continue
                    }
                    let callID = (params["callId"] as? String) ?? "\(id)"
                    var call = DesktopToolCall(id: callID, name: tool, args: params["arguments"] as? [String: Any] ?? [:])
                    call.malformed = params["arguments"] != nil && !(params["arguments"] is [String: Any])
                    let first = Date().timeIntervalSince(start)
                    await server.hold(callID: callID, requestID: id, name: tool)
                    let result = await run(call)
                    if call.name == "done" {
                        await server.answer(callID: callID, text: "Finished. End your turn now.", images: [], success: !result.isError)
                        await server.endThread()
                    }
                    return DesktopTurn(text: text, calls: [call], stopReason: "tool_use", headers: headers, firstCall: first,
                                       total: Date().timeIntervalSince(start))
                }
                switch message.method {
                case "item/started":
                    let kind = (params["item"] as? [String: Any])?["type"] as? String ?? ""
                    if !DesktopCodexLaunch.allowedItems.contains(kind) {
                        await server.endThread()
                        throw DesktopProviderError("Codex started a \(kind) step, which ironpet does not allow.")
                    }
                case "item/agentMessage/delta":
                    text += params["delta"] as? String ?? ""
                case "error":
                    if params["willRetry"] as? Bool != true {
                        throw DesktopProviderError("Codex: \(((params["error"] as? [String: Any])?["message"] as? String) ?? "error")")
                    }
                case "turn/completed":
                    if (params["turn"] as? [String: Any])?["status"] as? String == "failed" { throw DesktopProviderError("The Codex turn failed.") }
                    return DesktopTurn(text: text, calls: [], stopReason: "end_turn", headers: headers, firstCall: nil,
                                       total: Date().timeIntervalSince(start))
                default:
                    break
                }
            }
            try Task.checkCancellation()
            throw DesktopProviderError("The Codex CLI stopped in the middle of the request.")
        } onCancel: {
            Task { await server.interrupt() }
        }
    }
}
