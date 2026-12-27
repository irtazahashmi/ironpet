import Foundation
import IronPetKit

/// A tool call as ACP describes it, from `tool_call`, `tool_call_update` and `session/request_permission`.
package struct ACPToolCall {
    package var id: String
    package var title: String
    /// ACP's tool kind: read, edit, delete, move, search, execute, think, fetch, switch_mode or other.
    package var kind: String
    package var rawInput: Any?
    package var paths: [String]
    /// The agent's own tool name when it gives one (the Claude adapter sends `_meta.claudeCode.toolName`).
    package var toolName: String?
    /// The tool call of the subagent this call runs under. The Claude adapter stamps `_meta.claudeCode.parentToolUseId`
    /// on every update that comes from a subagent, including a background one. Nil for the main agent's own calls.
    package var parentToolUseID: String?
    /// The answers the agent offered with `session/request_permission`, in its order. Empty for a call that is not a request.
    package var permissionOptions: [PermissionOption] = []

    package init(id: String = "", title: String = "", kind: String = "other", rawInput: Any? = nil, paths: [String] = [], toolName: String? = nil,
         parentToolUseID: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.rawInput = rawInput
        self.paths = paths
        self.toolName = toolName
        self.parentToolUseID = parentToolUseID
    }

    /// The parent tool-use id an update's `_meta` names, if it comes from a subagent.
    package static func parentID(in update: JSON) -> String? {
        let id = (((update["_meta"] as? JSON)?["claudeCode"] as? JSON)?["parentToolUseId"]) as? String
        return id?.isEmpty == false ? id : nil
    }

    package init(json: JSON) {
        self.init()
        merge(json)
    }

    /// Applies the fields an update carries; fields it leaves out keep their value.
    package mutating func merge(_ json: JSON) {
        if let value = json["toolCallId"] as? String { id = value }
        if let value = json["title"] as? String, !value.isEmpty { title = value }
        if let value = json["kind"] as? String { kind = value }
        if let value = json["rawInput"], !(value is NSNull) { rawInput = value }
        if let locations = json["locations"] as? [JSON] {
            let found = locations.compactMap { $0["path"] as? String }
            if !found.isEmpty { paths = found }
        }
        if let name = ((json["_meta"] as? JSON)?["claudeCode"] as? JSON)?["toolName"] as? String { toolName = name }
        if let parent = Self.parentID(in: json) { parentToolUseID = parent }
    }

    package var input: JSON { rawInput as? JSON ?? [:] }

    /// The shell command, from the arguments or, when the agent sends none, from a title like "`ls .`".
    package var command: String {
        if let text = input["command"] as? String { return text }
        if let parts = input["command"] as? [String] { return parts.joined(separator: " ") }
        if let text = rawInput as? String { return text }
        return title.trimmingCharacters(in: CharacterSet(charactersIn: "` "))
    }

    /// The file a tool reads or changes.
    package var path: String? {
        paths.first ?? (input["file_path"] ?? input["path"] ?? input["target_file"] ?? input["notebook_path"]) as? String
    }

    /// Every path the call names, a move's destination included.
    package var allPaths: [String] {
        let keys = ["file_path", "path", "target_file", "notebook_path", "source", "destination", "new_path", "old_path", "target", "from", "to"]
        return paths + keys.compactMap { input[$0] as? String }.filter { !$0.isEmpty }
    }

    /// Everything the agent passes in, as text for the approval card.
    package var arguments: String {
        if let text = rawInput as? String { return text }
        guard let object = rawInput, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Splits `mcp__server__tool` into its server and tool. Nil for tools that are not MCP names.
    package var mcp: (server: String, tool: String)? {
        for name in [toolName, title] {
            guard let name, name.hasPrefix("mcp__") else { continue }
            let parts = name.components(separatedBy: "__")
            if parts.count >= 3 { return (parts[1], parts.dropFirst(2).joined(separator: "__")) }
        }
        return nil
    }

    /// Safety cap for command text stored in a transcript tool row so huge inline scripts do not bloat saved threads.
    package static let maxCommandSummaryCharacters = 4_000

    /// Summary for the transcript, e.g. "Ran `npm test`". Long commands are kept (up to `maxCommandSummaryCharacters`)
    /// so the UI can truncate once at the end and reveal the full command on click.
    package var summary: String {
        let file = path.map { URL(fileURLWithPath: $0).lastPathComponent }
        switch kind {
        case "execute":
            let normalized = command
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.isEmpty { return "Ran `a command`" }
            let capped = normalized.count > Self.maxCommandSummaryCharacters
                ? String(normalized.prefix(Self.maxCommandSummaryCharacters)) + "…"
                : normalized
            return "Ran \(ChatToolSteps.inlineCode(capped))"
        case "edit": return "Edited \(file ?? "a file")"
        case "delete": return "Deleted \(file ?? "a file")"
        case "move": return "Moved \(file ?? "a file")"
        case "read": return "Read \(file ?? "a file")"
        case "search": return "Searched the codebase"
        case "fetch": return "Searched the web"
        default: return title.isEmpty ? "Used a tool" : title
        }
    }
}

package enum ApprovalPolicy: Equatable {
    case allow
    case ask(title: String, detail: String)
}

package enum ApprovalRules {
    /// MCP tool name prefixes treated as read-only (e.g. Sentry `search_issues`, Langfuse `getHealth`).
    package static let readOnlyMCPVerbs = ["get", "list", "search", "find", "fetch", "read", "describe", "whoami", "lookup", "show", "count"]

    package static func isReadOnlyMCP(_ tool: String) -> Bool {
        let name = tool.lowercased()
        return readOnlyMCPVerbs.contains { name == $0 || name.hasPrefix($0 + "_") || name.hasPrefix($0) && tool.dropFirst($0.count).first?.isUppercase == true }
    }

    /// ironpet's own inbox tools only read and write rows in `ironpet.db` and run nothing. The `screen_*` tools only
    /// read the stored, redacted captures. The `memory_*` tools write claims in `ironpet.db`, and `memory_forget` only moves them to a
    /// page's history, so none of them can lose anything, except `memory_merge`, which deletes the merged pages for good and so still asks.
    /// `desktop_helper_stop` only stops ironpet's own desktop agent and hides its helper. Of the assistant tools, those that start, steer or stop a job still ask.
    package static let ownTaskTools: Set<String> = Set(["inbox_list", "inbox_get", "inbox_note", "inbox_add", "inbox_done", "inbox_remove", "inbox_resolve",
                                         "screen_search", "screen_window", "desktop_activity", "desktop_helper_stop", RecordMCP.name,
                                         // The dashboard tools that only read. Creating, editing, deleting and posting still ask.
                                         "dashboards_list", "dashboards_get", "dashboards_data", "dashboards_screenshot"]).union(plainNamedTools)

    /// Tools whose names are plain enough (`memory_forget`, `status_overview`) to belong to another server.
    package static let plainNamedTools: Set<String> = AssistantMCP.ownTools
        .union(MemoryMCP.names.subtracting(["memory_merge"]))
        .union(WordListMCP.names)
        .union(SettingsMCP.readOnlyNames)
        .union([RecordMCP.name])

    /// Agents that name MCP tools `mcp__<server>__<tool>` must name the ironpet server; others report the bare tool name.
    package static func isOwnTaskTool(server: String?, tool: String) -> Bool {
        guard ownTaskTools.contains(tool) else { return false }
        if plainNamedTools.contains(tool) { return server == "ironpet" }
        return server == nil || server == "ironpet"
    }

    /// Whether a call is to one of IronPet's app tools. `apps_call` judges the tool inside it and asks about that one, so the agent's own
    /// permission request for it is answered without a card. A bare name is what an agent reports when it leaves out the server.
    package static func isAppsTool(_ call: ACPToolCall, among names: Set<String> = AppsMCP.names) -> Bool {
        let mcp = call.mcp
        guard mcp == nil || mcp?.server == "ironpet" else { return false }
        return names.contains(mcp?.tool ?? call.toolName ?? call.title)
    }

    package static func isAppsCall(_ call: ACPToolCall) -> Bool { isAppsTool(call, among: [AppsMCP.callName]) }

    /// Whether a call is to a tool that asks the user itself, so the agent's own permission request for it needs no card: `apps_call`, and
    /// the Mac Calendar and Reminders tools. The reads never need a card either.
    package static func asksInsideTool(_ call: ACPToolCall) -> Bool {
        isAppsTool(call, among: Set([AppsMCP.callName]).union(DeviceToolNames.names))
    }

    /// What a request's card says. A chat shows one for every request the agent sends, whatever its kind.
    package static func card(for call: ACPToolCall) -> (title: String, detail: String) {
        switch call.kind {
        case "read", "search", "think", "fetch":
            let target = call.path.map { URL(fileURLWithPath: $0).lastPathComponent }
            return (call.title.isEmpty ? "Use \(call.kind)\(target.map { " on " + $0 } ?? "")?" : call.title + "?", String(call.arguments.prefix(600)))
        case "execute":
            return ("Run this command?", call.command)
        case "edit", "delete", "move":
            let preview = ((call.input["content"] ?? call.input["new_string"] ?? call.input["new_source"]) as? String)?
                .split(separator: "\n", omittingEmptySubsequences: false).prefix(8).joined(separator: "\n")
            let verb = call.kind == "delete" ? "Delete" : call.kind == "move" ? "Move" : "Edit"
            let title = call.path.map { "\(verb) \(URL(fileURLWithPath: $0).lastPathComponent)?" } ?? "\(verb) a file?"
            return (title, [call.path, preview].compactMap { $0 }.joined(separator: "\n\n"))
        case "switch_mode":
            // Claude's exit-plan-mode request carries the plan as text. Show all of it: the user is approving it.
            let plan = call.input["plan"] as? String
            return (call.title.isEmpty ? "Change the mode?" : call.title, String((plan ?? call.arguments).prefix(6000)))
        default:
            let mcp = call.mcp
            let tool = mcp?.tool ?? call.toolName ?? call.title
            if let composio = ComposioApproval.card(server: mcp?.server, tool: tool, input: call.input) { return composio }
            let target = mcp.map { " (\($0.server))" } ?? ""
            return ("Use " + tool + target + "?", String(call.arguments.prefix(600)))
        }
    }

    /// Whether a run with nobody at the chat answers a permission request itself (a read, a read-only MCP
    /// tool, ironpet's own tools) or must ask. The agent only asks about calls its mode treats as risky, and ironpet applies no
    /// pattern of its own: no command is judged by its text. A chat does not use this, it shows a card for every request.
    package static func policy(for call: ACPToolCall) -> ApprovalPolicy {
        // The three app tools: `apps_call` asks about the tool inside it, and the other two only read.
        if isAppsTool(call) || isAppsTool(call, among: DeviceToolNames.names) { return .allow }
        // Composio's rule comes before the kind, because an agent may label a Composio send as a "fetch" and the kind must not allow it.
        if let composio = ComposioApproval.policy(server: call.mcp?.server, tool: call.mcp?.tool ?? call.toolName ?? call.title, input: call.input) { return composio }
        switch call.kind {
        case "read", "search", "think", "fetch":
            return .allow
        case "execute":
            return .ask(title: "Run this command?", detail: call.command)
        case "edit", "delete", "move":
            let card = card(for: call)
            return .ask(title: card.title, detail: card.detail)
        default:
            // MCP servers can change real systems (databases, issue trackers), so anything not read-only asks first.
            let mcp = call.mcp
            let tool = mcp?.tool ?? call.toolName ?? call.title
            if isReadOnlyMCP(tool) || isOwnTaskTool(server: mcp?.server, tool: tool) { return .allow }
            let card = card(for: call)
            return .ask(title: card.title, detail: card.detail)
        }
    }
}
