import Foundation
import IronPetKit

/// What a device answers to a list of its tools.
package struct DeviceToolList {
    package var name: String
    package var node: String?
    package var tools: [RemoteTool]

    package init(name: String, node: String?, tools: [RemoteTool]) {
        self.name = name; self.node = node; self.tools = tools
    }
}

/// How the Mac's agent talks to one other device: a paired Mac over its tool routes, or a phone over its tool channel.
package protocol DeviceToolRemote: Sendable {
    func list() async throws -> DeviceToolList
    /// Runs one tool. A call that needs approval answers `.needsApproval`, and nothing has run yet.
    func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome
    func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome
}

/// Another Mac, through the client this Mac holds for it.
package struct MacDeviceRemote: DeviceToolRemote {
    package let client: IronPetClient
    package let pairedName: String

    package init(client: IronPetClient, pairedName: String) { self.client = client; self.pairedName = pairedName }

    package func list() async throws -> DeviceToolList {
        let list = try await client.tools()
        return DeviceToolList(name: list.mac.name.isEmpty ? pairedName : list.mac.name, node: list.mac.nodeID, tools: list.tools)
    }

    package func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome {
        try await client.callTool(name, arguments: arguments, agent: agent)
    }

    package func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
        try await client.decideTool(approval, approve: approve)
    }
}

/// A phone or a desktop app, through its open tool channel. The device runs every call under its own rules, so a call never waits for
/// approval here.
package struct ChannelDeviceRemote: DeviceToolRemote {
    let channels: DeviceToolChannels
    let device: RemoteDevice

    package init(channels: DeviceToolChannels, device: RemoteDevice) { self.channels = channels; self.device = device }

    package func list() async throws -> DeviceToolList {
        let tools = try await channels.list(deviceID: device.id)
        return DeviceToolList(name: device.name, node: DeviceToolChannels.ranNode(of: device), tools: tools)
    }

    package func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome {
        let answer = try await channels.call(deviceID: device.id, name: name, arguments: arguments, agent: agent)
        return .finished(answer.result, run: answer.run)
    }

    package func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
        throw RemoteFailure(status: 404, code: "not_found", message: "a device asks no approval through its channel")
    }
}

/// One other device the Mac's agent may use.
package struct DeviceToolTarget {
    package var id: String
    /// The name the user gave the device. The tool names and the "Runs on" line use it.
    package var name: String
    package var remote: any DeviceToolRemote

    package init(id: String, name: String, remote: any DeviceToolRemote) { self.id = id; self.name = name; self.remote = remote }
}

/// The tools of the other devices, offered to this Mac's agent through ironpet's MCP, named by device, for example
/// `macbook_pro__files_read` or `iphone__calendar_events`. 
///
/// Reachability decides the list. Every `tools/list` asks each device again and shows the tools of the ones that answered within
/// `listTimeout`. A call asks the one device for its list first, so a device that dropped fails at once with "not reachable", and
/// nothing is queued: the call is never sent again when the device comes back. The running device's rules decide what runs. A call
/// that needs approval shows on this Mac with "Runs on: <device>" and runs only after Allow.
@MainActor
package final class DeviceTools {
    /// How long a device has to list its tools before it counts as out of reach. A device that is on answers in milliseconds.
    package static let listTimeout: TimeInterval = 4

    /// The name the agent sees for a device's tool, `<prefix>__<tool>`, cut to the 64 characters providers allow.
    package static func deviceToolName(prefix: String, tool: String) -> String { String("\(prefix)__\(tool)".prefix(64)) }

    /// `macbook_pro` for "MacBook Pro", before any suffix that keeps two prefixes apart.
    package static func prefixBase(for name: String) -> String {
        var base = String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while base.contains("__") { base = base.replacingOccurrences(of: "__", with: "_") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if base.isEmpty { base = "mac" }
        return String(base.prefix(24))
    }

    /// Asks the user. `runsOn` is the device's name. Nil means no answer: a decline.
    package typealias Approver = @MainActor (_ title: String, _ detail: String, _ runsOn: String) async -> Bool

    private let targets: () -> [DeviceToolTarget]
    private let approver: Approver
    private let asker: () -> String?
    private let timeout: TimeInterval

    /// The prefix each device got, by device id. A prefix stays with its device, so a call after the device dropped still finds it.
    private var prefixes: [String: String] = [:]
    private var names: [String: String] = [:]
    /// The prefixes in use, with the device that has each.
    private var taken: [String: String] = [:]
    /// For each tool name the model sees: the running device's node id and name, from the last list.
    private var nodes: [String: String] = [:]
    private var nodeNames: [String: String] = [:]
    /// Every device this server is paired with, connected or not. A prefix depends on this set and never on who connects first.
    private let paired: () -> [(id: String, name: String)]

    package init(asker: @escaping () -> String?, timeout: TimeInterval = DeviceTools.listTimeout, approver: @escaping Approver,
                 paired: @escaping () -> [(id: String, name: String)] = { [] }, targets: @escaping () -> [DeviceToolTarget]) {
        self.paired = paired
        self.asker = asker
        self.timeout = timeout
        self.approver = approver
        self.targets = targets
    }

    /// The tool definitions of the devices that answered, and the names of the ones that did not.
    package struct Listing {
        package var tools: [[String: Any]] = []
        package var unreachable: [String] = []
    }

    package func list() async -> Listing {
        let current = targets()
        let timeout = self.timeout
        let answers = await withTaskGroup(of: (Int, DeviceToolList?).self) { group -> [(Int, DeviceToolList?)] in
            for (index, target) in current.enumerated() {
                group.addTask { (index, await Self.list(target, timeout: timeout)) }
            }
            var all: [(Int, DeviceToolList?)] = []
            for await answer in group { all.append(answer) }
            return all.sorted { $0.0 < $1.0 }
        }
        var listing = Listing()
        var live: [String: String] = [:]
        var liveNames: [String: String] = [:]
        refreshPrefixes(for: current)
        for (index, list) in answers {
            let target = current[index]
            let prefix = prefix(for: target)
            guard let list else { listing.unreachable.append(target.name); continue }
            let shared = nameIsShared(target)
            for tool in list.tools {
                let name = DeviceTools.deviceToolName(prefix: prefix, tool: tool.name)
                listing.tools.append(Self.definition(named: name, device: target.name, shortID: shared ? Self.shortID(target.id) : nil, tool: tool))
                live[name] = list.node ?? target.id
                liveNames[name] = target.name
            }
        }
        nodes = live
        nodeNames = liveNames
        return listing
    }

    /// True when the name starts with the prefix of a device this Mac has seen.
    package func handles(_ toolName: String) -> Bool { device(forToolNamed: toolName) != nil }

    /// The node id of the device that runs the tool, for the tool row's `ranNode`. Nil for a tool of this Mac. The agent's own name for
    /// a call may carry the MCP server's prefix, as `mcp__ironpet__macbook_pro__files_read`.
    package func ranNode(forToolNamed name: String) -> String? {
        if let node = nodes[name] { return node }
        // The longest key wins, so a tool of one device cannot pass for a tool of another whose name it ends with.
        return nodes.filter { name.hasSuffix("__\($0.key)") }.max { $0.key.count < $1.key.count }?.value
    }

    /// The running device's name for the tool row's `ranName`, from the last list. Nil for a tool of this Mac.
    package func ranName(forToolNamed name: String) -> String? {
        if let device = nodeNames[name] { return device }
        return nodeNames.filter { name.hasSuffix("__\($0.key)") }.max { $0.key.count < $1.key.count }?.value
    }

    /// The result of the call as the MCP endpoint answers it: `content` and `isError`, with the run the call made.
    package struct Outcome {
        package var result: [String: Any]
        package var run: ToolRun?
    }

    package func call(_ name: String, arguments: [String: Any], agent: String?) async -> Outcome {
        guard let seen = device(forToolNamed: name) else { return Outcome(result: Self.text("no device offers \(name)", isError: true)) }
        let label = names[seen.id] ?? seen.name
        guard let target = targets().first(where: { $0.id == seen.id }) else { return Self.unreachable(label) }
        guard let list = await Self.list(target, timeout: timeout) else { return Self.unreachable(label) }
        let display = list.name.isEmpty ? target.name : list.name
        guard let tool = list.tools.first(where: { DeviceTools.deviceToolName(prefix: seen.prefix, tool: $0.name) == name }) else {
            return Outcome(result: Self.text("\(display) has no tool \(name)", isError: true))
        }
        var arguments = arguments
        var shellRunID: String?
        if tool.name == RemoteShell.shellRunName {
            // The same id on a second send makes the other Mac start nothing, so a dropped connection never runs a command twice.
            shellRunID = (arguments["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
            arguments["run_id"] = shellRunID
        }
        var outcome: RemoteToolOutcome
        do {
            outcome = try await target.remote.call(tool.name, arguments: arguments, agent: agent)
        } catch {
            if let shellRunID, Self.isTransportFailure(error) {
                // The run id is the same on a second send, so a repeat after the connection came back starts nothing twice.
                let output = DeviceTools.deviceToolName(prefix: seen.prefix, tool: RemoteShell.shellOutputName)
                return Outcome(result: Self.text("The connection to \(display) dropped while the command was starting. It may be running there as \(shellRunID). Do not run it again: call \(output) with id \(shellRunID) once \(display) is reachable.", isError: true))
            }
            return Self.failure(error, device: display, tool: tool.name)
        }
        // The device answers an approval with the result, so one round is enough. The bound stops a device that asks again and again.
        for _ in 0..<3 {
            switch outcome {
            case .finished(let result, let run):
                return Outcome(result: Self.text(result.text, isError: result.isError, images: result.images), run: run ?? ToolRun(name: tool.name, askedNode: asker(), askedAgent: agent ?? ToolRun.defaultAgent, ranNode: list.node ?? target.id, ranName: display))
            case .needsApproval(let request):
                let allowed = await approver(request.title, request.detail, request.runsOn.isEmpty ? display : request.runsOn)
                do {
                    outcome = try await target.remote.decide(request, approve: allowed)
                } catch {
                    return Self.failure(error, device: display, tool: tool.name)
                }
                if !allowed {
                    if case .finished(let result, _) = outcome, result.isError { return Outcome(result: Self.text(result.text, isError: true)) }
                    return Outcome(result: Self.text("The user declined, so \(display) ran nothing.", isError: true))
                }
            }
        }
        return Outcome(result: Self.text("\(display) kept asking for approval, so nothing was run.", isError: true))
    }

    // MARK: Names

    /// The first four hex digits of a device id, which tell apart two devices with the same name.
    private static func shortID(_ id: String) -> String {
        String(id.lowercased().filter { $0.isHexDigit }.prefix(4))
    }

    /// Whether another paired device has a name with the same prefix. Counts the connected devices too, since a targets list can name a
    /// device the pairing list does not.
    private func nameIsShared(_ target: DeviceToolTarget) -> Bool {
        let slug = DeviceTools.prefixBase(for: target.name)
        var ids = Set(paired().filter { DeviceTools.prefixBase(for: $0.name) == slug }.map(\.id))
        for other in targets() where DeviceTools.prefixBase(for: other.name) == slug { ids.insert(other.id) }
        ids.insert(target.id)
        return ids.count > 1
    }

    /// A device whose name is unique among all paired devices gets the plain slug. Devices with the same name each get the slug and
    /// four hex digits of their id, so a prefix never depends on which device connected first, and survives a restart.
    private func computePrefix(for target: DeviceToolTarget) -> String {
        let base = DeviceTools.prefixBase(for: target.name)
        var candidate = nameIsShared(target) ? "\(base)_\(Self.shortID(target.id))" : base
        // A rare clash (another kind of device with the same slug, or the same four digits) still gets a unique prefix.
        var count = 2
        let root = candidate
        while let owner = taken[candidate], owner != target.id { candidate = "\(root)_\(count)"; count += 1 }
        return candidate
    }

    private func refreshPrefixes(for current: [DeviceToolTarget]) {
        for target in current { _ = prefix(for: target) }
    }

    private func prefix(for target: DeviceToolTarget) -> String {
        names[target.id] = target.name
        let made = computePrefix(for: target)
        if let old = prefixes[target.id], old != made, taken[old] == target.id { taken[old] = nil }
        prefixes[target.id] = made
        taken[made] = target.id
        return made
    }

    private func device(forToolNamed name: String) -> (id: String, name: String, prefix: String)? {
        // A device that is reachable now has its prefix from this call, and one that dropped keeps the prefix it had.
        refreshPrefixes(for: targets())
        // The longest prefix wins, so `mac` does not take the tools of `mac_2`.
        let match = prefixes.filter { name.hasPrefix("\($0.value)__") }.max { $0.value.count < $1.value.count }
        return match.map { ($0.key, names[$0.key] ?? "", $0.value) }
    }

    // MARK: Helpers

    private nonisolated static func list(_ target: DeviceToolTarget, timeout: TimeInterval) async -> DeviceToolList? {
        await withTaskGroup(of: DeviceToolList?.self) { group in
            group.addTask { try? await target.remote.list() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func definition(named name: String, device: String, shortID: String?, tool: RemoteTool) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": [String: Any]()]
        if let text = tool.inputSchema, let data = text.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            schema = object
        }
        return ["name": name, "description": "Runs on \(device)\(shortID.map { " (device \($0))" } ?? ""). " + (tool.description ?? ""), "inputSchema": schema]
    }

    private static func unreachable(_ device: String) -> Outcome {
        Outcome(result: text("\(device) is not reachable, so nothing was run and nothing is queued. Tell the user.", isError: true))
    }

    /// A timeout or a connection that could not be made or kept, as opposed to an answer from the device.
    private static func isTransportFailure(_ error: Error) -> Bool {
        if let failure = error as? RemoteFailure { return failure.code == "not_reachable" || failure.code == "timeout" || failure.code == "result_unknown" }
        if let client = error as? ClientError {
            switch client {
            case .transport, .timedOut: return true
            default: return false
            }
        }
        return false
    }

    /// A refusal from the device keeps its words. A call that could not reach the device says so.
    private static func failure(_ error: Error, device: String, tool: String) -> Outcome {
        if let failure = error as? RemoteFailure {
            if failure.code == "result_unknown" || failure.code == "timeout" {
                return Outcome(result: text("The connection to \(device) dropped during the call, so it is not known whether \(tool) ran. It is not sent again. Check on \(device) before trying again.", isError: true))
            }
            if failure.code != "not_reachable" { return Outcome(result: text(failure.message, isError: true)) }
        }
        if let client = error as? ClientError {
            switch client {
            case .api(_, _, let message): return Outcome(result: text(message, isError: true))
            case .unauthorized: return Outcome(result: text("\(device) no longer accepts this Mac. Pair them again.", isError: true))
            default: break
            }
        }
        return unreachable(device)
    }

    /// A text block, then one image block for each picture the device sent. The pictures passed `RemoteToolResult`'s checks already.
    private static func text(_ text: String, isError: Bool, images: [RemoteToolImage] = []) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": text]]
        for image in images { content.append(["type": "image", "data": image.data, "mimeType": image.mimeType]) }
        return ["content": content, "isError": isError]
    }
}
