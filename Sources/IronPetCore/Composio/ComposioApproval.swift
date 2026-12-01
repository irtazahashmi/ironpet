import Foundation

/// Which Composio tool calls run without asking. Composio's MCP server exposes a few meta tools, and the app action (a Gmail send, a
/// Slack post) travels as `tool_slug` inside `COMPOSIO_MULTI_EXECUTE_TOOL`, so the verb to judge is in the arguments. Reads and drafts
/// run. Anything that sends, posts, deletes or pays asks, and so does an action whose name says neither read nor draft.
package enum ComposioApproval {
    package static let server = "composio"

    /// Meta tools that only look things up or hand back a connect link.
    package static let lookupTools: Set<String> = ["COMPOSIO_SEARCH_TOOLS", "COMPOSIO_GET_TOOL_SCHEMAS", "COMPOSIO_MANAGE_CONNECTIONS"]
    package static let executeTool = "COMPOSIO_MULTI_EXECUTE_TOOL"

    package static let askVerbs: Set<String> = ["send", "post", "delete", "remove", "pay", "transfer", "charge", "purchase", "publish", "reply", "forward"]
    package static let readVerbs: Set<String> = ["get", "list", "fetch", "search", "find", "read", "describe", "count", "check", "query", "retrieve",
                                                  "lookup", "show", "view", "draft", "drafts"]

    /// Whether one action (`GMAIL_SEND_EMAIL`) may run without asking.
    package static func runsWithoutAsking(slug: String) -> Bool {
        let words = Set(slug.lowercased().split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " }).map(String.init))
        return words.isDisjoint(with: askVerbs) && !words.isDisjoint(with: readVerbs)
    }

    /// The action names in a call's arguments: each entry of `tools` and a top-level `tool_slug`.
    package static func slugs(in input: JSON) -> [String] {
        var found = (input["tools"] as? [JSON] ?? []).compactMap { $0["tool_slug"] as? String }
        if let slug = input["tool_slug"] as? String { found.append(slug) }
        return found
    }

    /// The policy for a call to the Composio server, or nil when `server` is another one.
    package static func policy(server: String?, tool: String, input: JSON) -> ApprovalPolicy? {
        guard server == Self.server else { return nil }
        if lookupTools.contains(tool) { return .allow }
        // A per-action tool name, in case the server lists actions as tools.
        let actions = tool == executeTool ? slugs(in: input) : tool.hasPrefix("COMPOSIO_") ? [] : [tool]
        if !actions.isEmpty, actions.allSatisfy(runsWithoutAsking(slug:)) { return .allow }
        let card = card(server: server, tool: tool, input: input)!
        return .ask(title: card.title, detail: card.detail)
    }

    /// What the approval card says: the actions about to run, instead of the meta tool's name.
    package static func card(server: String?, tool: String, input: JSON) -> (title: String, detail: String)? {
        guard server == Self.server else { return nil }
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

/// A link Composio gives for connecting an app, found in the result of a tool call.
package struct ComposioConnectLink: Equatable {
    package var app: String?
    package var url: URL

    /// The text the chat shows for it.
    package var markdown: String {
        "Connect \(app ?? "this app") to continue: [Approve in Composio](\(url.absoluteString)). Composio keeps the connection, and I carry on once you approve."
    }

    /// Connect links in a tool result's text. Only https links on composio.dev count, so a result cannot plant another address.
    package static func find(in text: String) -> [ComposioConnectLink] {
        var links: [ComposioConnectLink] = []
        if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) {
            collect(object, app: nil, into: &links)
        }
        return links
    }

    private static func collect(_ value: Any, app: String?, into links: inout [ComposioConnectLink]) {
        if let object = value as? JSON {
            let name = (object["toolkit"] ?? object["app"] ?? object["toolkit_slug"] ?? object["name"]) as? String ?? app
            for key in ["redirect_url", "redirectUrl", "connect_url", "auth_url"] {
                if let text = object[key] as? String, let url = URL(string: text), url.scheme == "https",
                   let host = url.host?.lowercased(), host == "composio.dev" || host.hasSuffix(".composio.dev"),
                   !links.contains(where: { $0.url == url }) {
                    links.append(ComposioConnectLink(app: name?.capitalized, url: url))
                }
            }
            for child in object.values { collect(child, app: name, into: &links) }
        } else if let array = value as? [Any] {
            for child in array { collect(child, app: app, into: &links) }
        } else if let text = value as? String, text.hasPrefix("{") || text.hasPrefix("["), let data = text.data(using: .utf8),
                  let nested = try? JSONSerialization.jsonObject(with: data) {
            collect(nested, app: app, into: &links)
        }
    }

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
