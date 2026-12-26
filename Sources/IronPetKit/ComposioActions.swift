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

    /// Words that change something. `view`, `list`, `check` and `count` are also nouns, so `UPDATE_VIEW` and `CREATE_LIST` hold a read
    /// word and still change data: a name with one of these asks, unless it also says `draft`.
    public static let changeVerbs: Set<String> = [
        "create", "update", "edit", "set", "add", "move", "archive", "unarchive", "rename", "modify", "change", "insert", "write", "upload",
        "import", "merge", "assign", "unassign", "close", "reopen", "restore", "duplicate", "copy", "clone", "invite", "share", "grant",
        "revoke", "cancel", "complete", "start", "stop", "run", "execute", "trigger", "submit", "apply", "patch", "put", "append", "replace",
        "save", "mark", "toggle", "enable", "disable", "resolve", "approve", "reject", "transition", "link", "unlink", "attach", "detach",
        "tag", "untag", "label", "follow", "unfollow", "subscribe", "unsubscribe", "register", "deploy", "schedule", "book", "order",
        "invoke", "call", "launch", "reset", "clear", "empty", "trash", "rotate", "sync", "convert", "generate",
    ]

    /// The lowercase words of a tool name, split at `_`, `-`, spaces, dots, slashes and camelCase.
    public static func words(of name: String) -> Set<String> {
        var spaced = ""
        var previous: Character = " "
        for character in name {
            if character.isUppercase, previous.isLowercase { spaced.append(" ") }
            spaced.append(character)
            previous = character
        }
        let parts = spaced.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        return Set(parts.map(String.init))
    }

    /// Whether one action (`GMAIL_SEND_EMAIL`) may run without asking: it has a read or draft word, none of the sending, posting, deleting
    /// or paying words, and no word that changes something unless it is a draft.
    public static func runsWithoutAsking(slug: String) -> Bool {
        let words = words(of: slug)
        guard words.isDisjoint(with: askVerbs), !words.isDisjoint(with: readVerbs) else { return false }
        return words.isDisjoint(with: changeVerbs) || !words.isDisjoint(with: ["draft", "drafts"])
    }

    /// Whether a tool of a directly connected app may run without asking. The user's allowed list wins. A server's destructive hint
    /// always asks, and a tool it marks as not read-only asks unless its name says draft. Without hints the name decides, as for Composio.
    public static func directToolRunsWithoutAsking(name: String, readOnlyHint: Bool?, destructiveHint: Bool?, allowed: [String]) -> Bool {
        if allowed.contains(name) { return true }
        if destructiveHint == true { return false }
        if readOnlyHint == false { return !words(of: name).isDisjoint(with: ["draft", "drafts"]) && runsWithoutAsking(slug: name) }
        if readOnlyHint == true { return true }
        return runsWithoutAsking(slug: name)
    }

    /// The action names in a call's arguments: each entry of `tools` and a top-level `tool_slug`.
    public static func slugs(in input: [String: Any]) -> [String] {
        var found = (input["tools"] as? [[String: Any]] ?? []).compactMap { $0["tool_slug"] as? String }
        if let slug = input["tool_slug"] as? String { found.append(slug) }
        return found
    }
}
