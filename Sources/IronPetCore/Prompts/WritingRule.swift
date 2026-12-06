import Foundation

/// Where a writing rule applies: every app, one app by bundle id, or one website by host.
package enum WritingRuleScope: Hashable, Sendable, Codable, CustomStringConvertible {
    case all
    /// An app's bundle id, lowercased.
    case app(String)
    /// A website's host, lowercased and without `www.`.
    case website(String)

    /// An app scope with the bundle id lowercased, so `com.tinyspeck.slackmacgap` and its capitalised form are one scope.
    package static func app(bundleId: String) -> WritingRuleScope { .app(bundleId.trimmingCharacters(in: .whitespaces).lowercased()) }

    /// A website scope from a host or an address: lowercased, without scheme, path, port or `www.`. Nil when nothing is left.
    package static func website(host raw: String) -> WritingRuleScope? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let host = URLComponents(string: text)?.host, !host.isEmpty {
            text = host
        } else if let host = URLComponents(string: "https://" + text)?.host, !host.isEmpty {
            text = host
        }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        while text.hasSuffix(".") { text.removeLast() }
        return text.isEmpty ? nil : .website(text)
    }

    /// The scope of a reply draft: the page's host for a browser http(s) page, otherwise the app. A browser window with no address or
    /// another scheme (`chrome://newtab`, `file:`) is the app.
    package static func resolve(bundleId: String, url: String?) -> WritingRuleScope {
        if CaptureFloor.isBrowser(bundleId), let url, let components = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
           let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let host = CaptureURL.host(url), let site = website(host: host) {
            return site
        }
        return app(bundleId: bundleId)
    }

    /// Stored form: `all`, `app:<bundle id>` or `site:<host>`.
    package var description: String {
        switch self {
        case .all: return "all"
        case .app(let id): return "app:" + id
        case .website(let host): return "site:" + host
        }
    }

    package init?(stored: String) {
        if stored == "all" {
            self = .all
        } else if stored.hasPrefix("app:"), stored.count > 4 {
            self = .app(bundleId: String(stored.dropFirst(4)))
        } else if stored.hasPrefix("site:"), let site = WritingRuleScope.website(host: String(stored.dropFirst(5))) {
            self = site
        } else {
            return nil
        }
    }

    package init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let scope = WritingRuleScope(stored: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown writing rule scope \"\(raw)\""))
        }
        self = scope
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Where a rule came from.
package enum WritingRuleSource: String, Codable, Sendable, CaseIterable {
    /// The user added it, by hand or from an edited weekly profile.
    case user
    /// Learned from the user's edits to a draft before sending.
    case edits
    /// Observed in messages the user sent.
    case sent
}

/// One writing rule that reply drafts and rewrites follow, such as "Short and casual, no greeting".
package struct WritingRule: Codable, Equatable, Identifiable, Sendable {
    package init(id: String = WritingRule.newID(), text: String, scope: WritingRuleScope, scopeName: String? = nil, source: WritingRuleSource,
                 enabled: Bool = true, edited: Bool = false, created: Date = Date(), updated: Date? = nil) {
        self.id = id
        self.text = text
        self.scope = scope
        self.scopeName = scopeName
        self.source = source
        self.enabled = enabled
        self.edited = edited
        self.created = created
        self.updated = updated ?? created
    }

    /// Stable across edits and devices, so sync can match a rule later.
    package var id: String
    /// One short sentence.
    package var text: String
    package var scope: WritingRuleScope
    /// The app's name for an app scope, for display. Nil for the other scopes or when it is not known.
    package var scopeName: String?
    package var source: WritingRuleSource
    /// Off pauses the rule: it stays in the list and stays out of prompts.
    package var enabled: Bool
    /// The user changed the text. Learning never rewrites or replaces an edited rule.
    package var edited: Bool
    package var created: Date
    package var updated: Date

    package static func newID() -> String { "wr_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
}

/// A deleted rule: its scope and normalised text, so learning does not add it again.
package struct WritingRuleTombstone: Codable, Equatable, Sendable {
    package init(id: String, scope: WritingRuleScope, text: String, deleted: Date) {
        self.id = id
        self.scope = scope
        self.text = text
        self.deleted = deleted
    }

    /// The deleted rule's id.
    package var id: String
    package var scope: WritingRuleScope
    /// `WritingStyle.normalised` text.
    package var text: String
    package var deleted: Date
}

/// Rule text helpers and the prompt part. No storage here.
package enum WritingStyle {
    /// Longest rule text. A rule is meant to be one sentence; an edited weekly profile that became a rule can be longer.
    package static let maxRuleCharacters = 1_200
    /// The most rules and characters the prompt takes, scope rules first.
    package static let maxPromptRules = 30
    package static let maxPromptCharacters = 3_000

    /// The text a tombstone and a duplicate check compare: lowercased, without diacritics, with runs of whitespace as one space and no
    /// trailing full stop or exclamation mark.
    package static func normalised(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var out = folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while let last = out.last, ".!;".contains(last) { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The rule text as stored: trimmed, at most `maxRuleCharacters`. Empty when nothing is left.
    package static func cleaned(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxRuleCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The enabled rules for a draft in `scope`: that scope's rules first, then the all-apps rules, each in the order they were added.
    package static func enabled(_ rules: [WritingRule], for scope: WritingRuleScope) -> [WritingRule] {
        let ordered = rules.enumerated().sorted { ($0.element.created, $0.offset) < ($1.element.created, $1.offset) }.map(\.element)
        let own = scope == .all ? [] : ordered.filter { $0.enabled && $0.scope == scope }
        return own + ordered.filter { $0.enabled && $0.scope == .all }
    }

    /// The prompt part for the rules, or "" when there are none. Rules for the app or website come before the all-apps rules, and win
    /// when the two disagree.
    package static func block(_ rules: [WritingRule], scope: WritingRuleScope) -> String {
        var lines: [String] = []
        var size = 0
        for rule in rules.prefix(maxPromptRules) {
            let text = rule.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let line = "- " + text.replacingOccurrences(of: "\n", with: "\n  ")
            size += line.count
            if size > maxPromptCharacters, !lines.isEmpty { break }
            lines.append(line)
        }
        guard !lines.isEmpty else { return "" }
        let header = scope == .all
            ? "The user's writing rules. Follow them:"
            : "The user's writing rules for this app or website and for all apps. Follow them. When two disagree, the first one wins:"
        return header + "\n" + lines.joined(separator: "\n")
    }
}

/// A scope the user can pick for a new rule or filter the list by, with the name to show.
package struct WritingScopeOption: Hashable, Sendable, Identifiable {
    package init(scope: WritingRuleScope, name: String) {
        self.scope = scope
        self.name = name
    }

    package var scope: WritingRuleScope
    /// The app's name, or the website's host.
    package var name: String
    package var id: String { scope.description }

    /// How a rule's scope reads in a list: "All apps", the app's name (its bundle id when the name is not known), or the host.
    package static func name(of scope: WritingRuleScope, appName: String? = nil) -> String {
        switch scope {
        case .all: return "All apps"
        case .app(let id): return appName.flatMap { $0.isEmpty ? nil : $0 } ?? id
        case .website(let host): return host
        }
    }

    /// The scopes of `rules` and of `others`, once each, without all apps, sorted by name. A rule's own app name wins over another's.
    package static func merged(rules: [WritingRule], others: [WritingScopeOption]) -> [WritingScopeOption] {
        var byScope: [WritingRuleScope: String] = [:]
        for option in others where option.scope != .all { byScope[option.scope] = option.name }
        for rule in rules where rule.scope != .all {
            if let name = rule.scopeName, !name.isEmpty {
                byScope[rule.scope] = name
            } else if byScope[rule.scope] == nil {
                byScope[rule.scope] = name(of: rule.scope)
            }
        }
        return byScope.map { WritingScopeOption(scope: $0.key, name: $0.value) }
            .sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
    }
}

extension WritingStyle {
    /// What Settings → Writing style lists. `scope` nil is every rule. `.all` is only the all-apps rules. An app or website is its own rules
    /// and then the all-apps rules, as a draft there follows them. `query` matches the text or the scope's name, ignoring case and
    /// diacritics. Rules keep the order they were added within each group; without a scope, all-apps rules come first and the rest by
    /// scope name. `names` gives an app's name when its rules have none, as the row shows it.
    package static func listed(_ rules: [WritingRule], scope: WritingRuleScope?, query: String,
                               names: [WritingRuleScope: String] = [:]) -> [WritingRule] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func name(_ rule: WritingRule) -> String { WritingScopeOption.name(of: rule.scope, appName: rule.scopeName ?? names[rule.scope]) }
        func matches(_ rule: WritingRule) -> Bool {
            let haystack = rule.text + " " + name(rule)
            return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        let ordered = rules.enumerated().sorted { ($0.element.created, $0.offset) < ($1.element.created, $1.offset) }.map(\.element)
        let picked: [WritingRule]
        switch scope {
        case nil:
            picked = ordered.filter { $0.scope == .all }
                + ordered.filter { $0.scope != .all }.enumerated()
                    .sorted { (name($0.element).localizedLowercase, $0.element.scope.description, $0.offset)
                        < (name($1.element).localizedLowercase, $1.element.scope.description, $1.offset) }
                    .map(\.element)
        case .all?:
            picked = ordered.filter { $0.scope == .all }
        case let own?:
            picked = ordered.filter { $0.scope == own } + ordered.filter { $0.scope == .all }
        }
        return words.isEmpty ? picked : picked.filter(matches)
    }

    /// The label for where a rule came from.
    package static func sourceLabel(_ source: WritingRuleSource) -> String {
        switch source {
        case .user: return "Added by you"
        case .edits: return "Learned from edits"
        case .sent: return "From messages you sent"
        }
    }
}
