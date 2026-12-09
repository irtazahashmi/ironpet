import Foundation

/// The shell commands the built-in inbox review may run when the chat agent's permission mode still asks about them.
/// The allow-list is deliberately small: one simple command, matched on program and subcommand. A compound command, a
/// substitution, a redirect or anything the parser does not understand is refused.
package enum ReviewShellPolicy {
    /// True when `command` is one simple, read-only command from the list.
    package nonisolated static func allows(_ command: String) -> Bool {
        guard var words = tokens(command), !words.isEmpty else { return false }
        // An optional `GH_HOST=host` in front, for GitHub Enterprise. No other variable.
        if let first = words.first, first.hasPrefix("GH_HOST=") {
            let host = first.dropFirst("GH_HOST=".count)
            guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return false }
            words.removeFirst()
        }
        guard let program = words.first else { return false }
        let rest = Array(words.dropFirst())
        switch program {
        case "gh": return gh(rest)
        case "acli": return acli(rest)
        case "gws": return gws(rest)
        case "hc": return hc(rest)
        default: return false
        }
    }

    // MARK: Parsing

    /// Splits a command into words, or nil when it holds anything that could run a second command or redirect.
    /// Unquoted text may not hold `; & | < > ` $ ( ) { } \ ! *`, `?` or a newline. Single quotes are literal. Double quotes
    /// may not hold `$`, a backtick, `\` or `!`.
    static func tokens(_ command: String) -> [String]? {
        var words: [String] = []
        var current = "", inWord = false
        var quote: Character?
        for character in command {
            if let open = quote {
                if character == open { quote = nil; continue }
                if open == "\"", "$`\\!".contains(character) { return nil }
                if character == "\n" || character == "\r" || character == "\0" { return nil }
                current.append(character)
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                inWord = true
            case " ", "\t":
                if inWord { words.append(current); current = ""; inWord = false }
            default:
                if ";&|<>`$(){}\\!*?\n\r\0".contains(character) { return nil }
                current.append(character)
                inWord = true
            }
        }
        guard quote == nil else { return nil }
        if inWord { words.append(current) }
        return words
    }

    private static func positionals(_ words: [String]) -> [String] { words.prefix { !$0.hasPrefix("-") }.map { $0 } }

    // MARK: gh

    private static func gh(_ words: [String]) -> Bool {
        guard let group = words.first else { return false }
        let rest = Array(words.dropFirst())
        switch group {
        case "pr":
            guard let verb = rest.first, ["view", "list", "checks"].contains(verb) else { return false }
            // `--web` opens a browser, `--watch` never returns.
            return !rest.contains { ["--web", "-w", "--watch"].contains($0) }
        case "api":
            return ghAPI(rest)
        default:
            return false
        }
    }

    /// `gh api` with GET only. Any flag that sets a body, a method other than GET or a file is refused, and so is GraphQL, which is POST.
    private static func ghAPI(_ words: [String]) -> Bool {
        let withValue: Set<String> = ["--jq", "-q", "--template", "-t", "--hostname", "--header", "-H", "--cache"]
        let bare: Set<String> = ["--paginate", "--slurp", "--include", "-i", "--silent", "--verbose"]
        var endpoint: String?
        var index = 0
        while index < words.count {
            let word = words[index]
            if word == "--method" || word == "-X" {
                guard index + 1 < words.count, words[index + 1].uppercased() == "GET" else { return false }
                index += 2
            } else if word.hasPrefix("--method=") {
                guard word.dropFirst("--method=".count).uppercased() == "GET" else { return false }
                index += 1
            } else if word.hasPrefix("-X"), word.count > 2 {
                guard word.dropFirst(2).uppercased() == "GET" else { return false }
                index += 1
            } else if withValue.contains(word) {
                guard index + 1 < words.count else { return false }
                index += 2
            } else if bare.contains(word) {
                index += 1
            } else if word.hasPrefix("-") {
                return false
            } else {
                guard endpoint == nil else { return false }
                endpoint = word
                index += 1
            }
        }
        guard let endpoint else { return false }
        return endpoint.lowercased() != "graphql" && !endpoint.lowercased().hasPrefix("/graphql") && !endpoint.hasPrefix("@")
    }

    // MARK: acli

    private static func acli(_ words: [String]) -> Bool {
        guard words.count >= 3, words[0] == "jira", words[1] == "workitem", ["view", "search"].contains(words[2]) else { return false }
        return !words.contains { ["--web", "-w"].contains($0) }
    }

    // MARK: gws

    /// `gws gmail ...` and `gws calendar ...` where the resource path ends in `list` or `get`.
    private static func gws(_ words: [String]) -> Bool {
        guard let service = words.first, ["gmail", "calendar"].contains(service) else { return false }
        let path = positionals(Array(words.dropFirst()))
        guard let verb = path.last, ["list", "get"].contains(verb) else { return false }
        // Whatever follows are flags and their values. A path word must be a plain name.
        return path.allSatisfy { $0.allSatisfy { $0.isLetter || $0.isNumber } }
    }

    // MARK: hc

    /// `hc ls`, `hc get`, `hc read` and `hc file read`, each with an optional `--on machine`.
    private static func hc(_ words: [String]) -> Bool {
        var rest = words
        if let on = rest.firstIndex(of: "--on") {
            guard on + 1 < rest.count, !rest[on + 1].hasPrefix("-") else { return false }
            rest.removeSubrange(on...on + 1)
        }
        guard let verb = rest.first else { return false }
        switch verb {
        case "ls", "get", "read":
            return true
        case "file":
            return rest.count >= 2 && rest[1] == "read"
        default:
            return false
        }
    }
}
