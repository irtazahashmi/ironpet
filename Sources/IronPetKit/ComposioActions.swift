import Foundation

/// Which Composio actions run without asking. The Mac's approval cards and the iPhone agent's tools judge an action the same way: reads and
/// drafts run, and anything that sends, posts, deletes or pays asks, as does an action whose name says neither read nor draft.
public enum ComposioActions {
    /// Meta tools that only look things up or hand back a connect link.
    public static let lookupTools: Set<String> = ["COMPOSIO_SEARCH_TOOLS", "COMPOSIO_GET_TOOL_SCHEMAS", "COMPOSIO_MANAGE_CONNECTIONS"]
    public static let executeTool = "COMPOSIO_MULTI_EXECUTE_TOOL"

    public static let askVerbs: Set<String> = ["send", "post", "delete", "remove", "pay", "transfer", "charge", "purchase", "publish", "reply", "forward"]
    public static let readVerbs: Set<String> = ["get", "list", "fetch", "search", "find", "read", "describe", "count", "check", "query", "retrieve",
                                                 "lookup", "show", "view", "draft", "drafts"]

    /// Whether one action (`GMAIL_SEND_EMAIL`) may run without asking.
    public static func runsWithoutAsking(slug: String) -> Bool {
        let words = Set(slug.lowercased().split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " }).map(String.init))
        return words.isDisjoint(with: askVerbs) && !words.isDisjoint(with: readVerbs)
    }

    /// The action names in a call's arguments: each entry of `tools` and a top-level `tool_slug`.
    public static func slugs(in input: [String: Any]) -> [String] {
        var found = (input["tools"] as? [[String: Any]] ?? []).compactMap { $0["tool_slug"] as? String }
        if let slug = input["tool_slug"] as? String { found.append(slug) }
        return found
    }
}
