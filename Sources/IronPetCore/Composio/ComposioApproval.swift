import IronPetKit
import Foundation

/// Which Composio tool calls run without asking. Composio's MCP server exposes a few meta tools, and the app action (a Gmail send, a
/// Slack post) travels as `tool_slug` inside `COMPOSIO_MULTI_EXECUTE_TOOL`, so the verb to judge is in the arguments. Reads and drafts
/// run. Anything that sends, posts, deletes or pays asks, and so does an action whose name says neither read nor draft.
package enum ComposioApproval {
    package static let server = "composio"

    package static let lookupTools = ComposioActions.lookupTools
    package static let executeTool = ComposioActions.executeTool
    package static let askVerbs = ComposioActions.askVerbs
    package static let readVerbs = ComposioActions.readVerbs

    /// Whether one action (`GMAIL_SEND_EMAIL`) may run without asking.
    package static func runsWithoutAsking(slug: String) -> Bool { ComposioActions.runsWithoutAsking(slug: slug) }

    /// The action names in a call's arguments: each entry of `tools` and a top-level `tool_slug`.
    package static func slugs(in input: JSON) -> [String] { ComposioActions.slugs(in: input) }

    /// Whether a call is to Composio. Agents reach its tools through ironpet's own MCP server, as `mcp__ironpet__COMPOSIO_*`, and an
    /// agent that names tools without the server reports the bare `COMPOSIO_*` name.
    package static func owns(server: String?, tool: String) -> Bool {
        server == Self.server || ((server == nil || server == "ironpet") && tool.hasPrefix("COMPOSIO_"))
    }

    /// The policy for a call to Composio's tools, or nil for any other call.
    package static func policy(server: String?, tool: String, input: JSON) -> ApprovalPolicy? {
        guard owns(server: server, tool: tool) else { return nil }
        if lookupTools.contains(tool) { return .allow }
        // A per-action tool name, in case the server lists actions as tools.
        let actions = tool == executeTool ? slugs(in: input) : tool.hasPrefix("COMPOSIO_") ? [] : [tool]
        if !actions.isEmpty, actions.allSatisfy(runsWithoutAsking(slug:)) { return .allow }
        let card = card(server: server, tool: tool, input: input)!
        return .ask(title: card.title, detail: card.detail)
    }

    /// What the approval card says: the actions about to run, instead of the meta tool's name.
    package static func card(server: String?, tool: String, input: JSON) -> (title: String, detail: String)? {
        guard owns(server: server, tool: tool) else { return nil }
        let actions = tool == executeTool ? slugs(in: input) : []
        guard !actions.isEmpty else { return ("Use \(tool) (Composio)?", "") }
        let arguments = (input["tools"] as? [JSON] ?? []).compactMap { entry -> String? in
            guard let slug = entry["tool_slug"] as? String else { return nil }
            let body = entry["arguments"].flatMap { value -> String? in
                guard JSONSerialization.isValidJSONObject(value),
                      let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            return [slug, body].compactMap { $0 }.joined(separator: "\n")
        }
        return ("Run \(actions.joined(separator: ", ")) in Composio?", String(arguments.joined(separator: "\n\n").prefix(600)))
    }
}

extension ComposioConnectLink {
    /// Connect links in a `tool_call_update`: its text content and its raw output.
    package static func find(inUpdate update: JSON) -> [ComposioConnectLink] {
        var texts: [String] = []
        for item in update["content"] as? [JSON] ?? [] {
            if let text = item["text"] as? String { texts.append(text) }
            if let text = (item["content"] as? JSON)?["text"] as? String { texts.append(text) }
        }
        if let text = update["rawOutput"] as? String { texts.append(text) }
        if let object = update["rawOutput"], !(object is String), JSONSerialization.isValidJSONObject(object),
           let data = try? JSONSerialization.data(withJSONObject: object) { texts.append(String(decoding: data, as: UTF8.self)) }
        return texts.flatMap { find(in: $0) }
    }
}
