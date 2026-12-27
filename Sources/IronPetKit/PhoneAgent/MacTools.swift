import Foundation

/// The three calls the phone's agent makes to a paired Mac's tool routes. `IronPetClient` implements them; tests use a fake.
public protocol MacToolRemote: Sendable {
    func listTools() async throws -> RemoteToolList
    func call(_ name: String, arguments: [String: Any]) async throws -> RemoteToolOutcome
    func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome
}

extension IronPetClient: MacToolRemote {
    public func listTools() async throws -> RemoteToolList { try await tools() }

    public func call(_ name: String, arguments: [String: Any]) async throws -> RemoteToolOutcome {
        try await callTool(name, arguments: arguments, agent: ToolRun.defaultAgent)
    }

    public func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
        try await decideTool(approval, approve: approve)
    }
}

/// Asks the user before a Mac's tool runs. `runsOn` is the Mac's name, for the "Runs on: <name>" line of the card.
public protocol MacToolApprover: Sendable {
    func approve(title: String, detail: String, runsOn: String) async -> Bool
    /// The same question with the tool's name as the phone's agent sees it, `<mac>__<tool>`, so an approver can remember one tool of one Mac. The default asks without it.
    func approve(title: String, detail: String, runsOn: String, tool: String) async -> Bool
}

extension MacToolApprover {
    public func approve(title: String, detail: String, runsOn: String, tool: String) async -> Bool {
        await approve(title: title, detail: detail, runsOn: runsOn)
    }
}

/// One paired Mac the phone can ask for tools.
public struct MacToolTarget: Sendable {
    public var deviceID: String
    /// The name the user sees. Falls back to the address when the Mac never named itself.
    public var name: String
    public var remote: any MacToolRemote

    public init(deviceID: String, name: String, remote: any MacToolRemote) {
        self.deviceID = deviceID; self.name = name; self.remote = remote
    }
}

/// The tools of every Mac that answered, and the names of the paired Macs that did not. The list is read when a request starts, so it
/// follows reachability: a Mac that is off has no tools in it, and nothing is queued for it.
public struct MacTools: Sendable {
    public var tools: [any AgentTool]
    public var unreachable: [String]
    /// For each tool name the model sees: the Mac's own name for it and the Mac's node id, to record where the call ran.
    private var runs: [String: ToolRun]
    private var macNames: [String: String]
    /// The names of the Macs that answered.
    public var reachable: [String]

    public static let empty = MacTools(tools: [], unreachable: [], runs: [:], macNames: [:], reachable: [])

    /// How long a Mac has to list its tools before it counts as out of reach. A Mac that is on answers in milliseconds.
    public static let listTimeout: TimeInterval = 4

    /// The tool row of a call to one of these tools: the Mac's name for the tool and the Mac as the device that ran it.
    public func run(forToolNamed name: String) -> ToolRun? { runs[name] }

    /// The name of the Mac that runs the tool with this name.
    public func macName(forToolNamed name: String) -> String? { macNames[name] }

    /// Lists each Mac's tools at once. A Mac that fails or is slow lands in `unreachable`.
    public static func load(_ targets: [MacToolTarget], approver: any MacToolApprover, timeout: TimeInterval = listTimeout) async -> MacTools {
        let answers = await withTaskGroup(of: (Int, RemoteToolList?).self) { group -> [(Int, RemoteToolList?)] in
            for (index, target) in targets.enumerated() {
                group.addTask { (index, await list(target, timeout: timeout)) }
            }
            var all: [(Int, RemoteToolList?)] = []
            for await answer in group { all.append(answer) }
            return all.sorted { $0.0 < $1.0 }
        }
        var result = MacTools.empty
        var taken = Set<String>()
        for (index, list) in answers {
            let target = targets[index]
            guard let list else { result.unreachable.append(target.name); continue }
            // The Mac names itself, the same name its approvals use for "Runs on". The paired name is the fallback.
            let macName = list.mac.name.isEmpty ? target.name : list.mac.name
            result.reachable.append(macName)
            let prefix = uniquePrefix(for: macName, taken: &taken)
            // The phone has the word list tools itself and writes its own list, which reaches the Mac through sync, so the Mac's copies stay out.
            for tool in list.tools where !WordListAgent.toolNames.contains(tool.name) {
                let wrapped = MacTool(target: target, macName: macName, tool: tool, prefix: prefix, approver: approver)
                result.tools.append(wrapped)
                result.macNames[wrapped.name] = macName
                result.runs[wrapped.name] = ToolRun(name: tool.name, askedNode: nil, askedAgent: ToolRun.defaultAgent, ranNode: list.mac.nodeID ?? target.deviceID)
            }
        }
        return result
    }

    /// The lines the system prompt adds so the model names the Mac and says so when one is off.
    public var promptNote: String? {
        var lines: [String] = []
        if !reachable.isEmpty {
            lines.append("Tools whose names start with a Mac's name run on that Mac, \(reachable.joined(separator: ", ")). Say which Mac you used. The Mac's own rules decide what runs, and some calls ask the user first.")
        }
        if !unreachable.isEmpty {
            lines.append("These paired Macs are not reachable now: \(unreachable.joined(separator: ", ")). Their tools are not available. When the user needs one, say that the Mac is not reachable and that you did not queue the request. Do not try another tool in its place.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func list(_ target: MacToolTarget, timeout: TimeInterval) async -> RemoteToolList? {
        await withTaskGroup(of: RemoteToolList?.self) { group in
            group.addTask { try? await target.remote.listTools() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// The name the model sees for a device's tool, `<prefix>__<tool>`, cut to the 64 characters providers allow. The Mac's agent and the
    /// phone's agent use the same rule.
    public static func deviceToolName(prefix: String, tool: String) -> String { String("\(prefix)__\(tool)".prefix(64)) }

    /// `macbook_pro` for "MacBook Pro", before any suffix that keeps two prefixes apart.
    public static func prefixBase(for name: String) -> String {
        var base = String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while base.contains("__") { base = base.replacingOccurrences(of: "__", with: "_") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if base.isEmpty { base = "mac" }
        return String(base.prefix(24))
    }

    /// `macbook_pro` for "MacBook Pro". Two Macs with the same name get `_2`, so every tool name stays unique.
    public static func uniquePrefix(for name: String, taken: inout Set<String>) -> String {
        let base = prefixBase(for: name)
        var candidate = base
        var count = 2
        while taken.contains(candidate) { candidate = "\(base)_\(count)"; count += 1 }
        taken.insert(candidate)
        return candidate
    }
}

/// One tool of a Mac as the phone's agent sees it: named for the Mac, run by the Mac.
struct MacTool: AgentTool {
    let target: MacToolTarget
    let macName: String
    let tool: RemoteTool
    let prefix: String
    let approver: any MacToolApprover

    /// Providers allow 64 characters in a tool name. The Mac's tool name is cut first, so the Mac's name always shows.
    var name: String { MacTools.deviceToolName(prefix: prefix, tool: tool.name) }

    var detail: String {
        "Runs on \(macName). " + (tool.description ?? "")
    }

    var schema: [String: AgentJSON] {
        guard let text = tool.inputSchema, let data = text.data(using: .utf8),
              case .object(let object)? = try? JSONDecoder().decode(SchemaValue.self, from: data).value else {
            return Self.objectSchema([:])
        }
        return object
    }

    func run(_ arguments: [String: Any]) async throws -> String {
        // IronPetKit cannot import IronPetCore, so the names of RemoteShell are written out here.
        var arguments = arguments
        var shellRunID: String?
        if tool.name == "shell_run" {
            // The same id on a second send makes the Mac start nothing, so a dropped connection never runs a command twice.
            shellRunID = (arguments["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
            arguments["run_id"] = shellRunID
        }
        let outcome: RemoteToolOutcome
        do {
            outcome = try await target.remote.call(tool.name, arguments: arguments)
        } catch {
            if let shellRunID, let client = error as? ClientError, case .transport = client {
                throw droppedShell(shellRunID)
            }
            if let shellRunID, let client = error as? ClientError, case .timedOut = client {
                throw droppedShell(shellRunID)
            }
            throw failure(error)
        }
        return try await finish(outcome)
    }

    /// A `shell_run` whose connection dropped may be running on the Mac. The message sends the agent to `shell_output` so it does not run the command twice.
    private func droppedShell(_ id: String) -> AgentError {
        let output = MacTools.deviceToolName(prefix: prefix, tool: "shell_output")
        return AgentError("The connection to \(macName) dropped while the command was starting. It may be running there as \(id). Do not run it again: call \(output) with id \(id) once \(macName) is reachable.")
    }

    /// Follows a call to its end. A call that needs approval waits for the user on the phone, and the Mac runs it only after approve.
    private func finish(_ first: RemoteToolOutcome) async throws -> String {
        var outcome = first
        // The Mac answers an approval with the result, so one round is enough. The bound stops a Mac that asks again and again.
        for _ in 0..<3 {
            switch outcome {
            case .finished(let result, _):
                if result.isError { throw AgentError(result.text) }
                return result.text
            case .needsApproval(let request):
                let allowed = await approver.approve(title: request.title, detail: request.detail, runsOn: request.runsOn, tool: name)
                do {
                    outcome = try await target.remote.decide(request, approve: allowed)
                } catch {
                    throw failure(error)
                }
                if !allowed {
                    if case .finished(let result, _) = outcome, result.isError { throw AgentError(result.text) }
                    throw AgentError("The user declined, so \(macName) ran nothing.")
                }
            }
        }
        throw AgentError("\(macName) kept asking for approval, so nothing was run.")
    }

    /// A call that could not reach the Mac says so and says nothing was queued. A refusal from the Mac keeps the Mac's own words.
    private func failure(_ error: Error) -> AgentError {
        if let client = error as? ClientError {
            switch client {
            case .api(_, _, let message): return AgentError(message)
            case .unauthorized: return AgentError("\(macName) no longer accepts this phone. Pair the phone with it again.")
            case .certificateMismatch: return AgentError("\(macName) has a new certificate. Pair the phone with it again.")
            case .transport, .timedOut, .invalidResponse, .pairingDenied, .pairingExpired: break
            }
        }
        return AgentError("\(macName) is not reachable, so nothing was run and nothing is queued. Tell the user.")
    }

    /// Reads a JSON schema into `AgentJSON` with its types intact, so a boolean stays a boolean.
    private struct SchemaValue: Decodable {
        var value: AgentJSON

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let v = try? c.decode(Bool.self) { value = .bool(v) }
            else if let v = try? c.decode(Double.self) { value = .number(v) }
            else if let v = try? c.decode(String.self) { value = .string(v) }
            else if let v = try? c.decode([SchemaValue].self) { value = .array(v.map(\.value)) }
            else { value = .object(try c.decode([String: SchemaValue].self).mapValues(\.value)) }
        }
    }
}
