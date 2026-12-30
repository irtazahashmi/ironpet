import Foundation

/// One sent message the user wrote, as screen capture stored it (already redacted).
package struct SentMessage: Equatable, Sendable {
    package init(text: String, app: CaptureApp, title: String, url: String?, windowId: Int64, at: Date) {
        self.text = text
        self.app = app
        self.title = title
        self.url = url
        self.windowId = windowId
        self.at = at
    }

    package var text: String
    package var app: CaptureApp
    package var title: String
    package var url: String?
    package var windowId: Int64
    package var at: Date
}

/// A writing profile from the old weekly job in `reply-voice.json`. Nothing writes or reads that file any more, except
/// `WritingStyleStore.migrateVoiceProfiles`, which turns an edited profile into a rule once.
package struct VoiceProfile: Codable, Equatable, Sendable {
    package init(language: String, kind: String, text: String, edited: Bool = false, updated: Date = Date()) {
        self.language = language
        self.kind = kind
        self.text = text
        self.edited = edited
        self.updated = updated
    }

    /// A two-letter language code such as `en` or `de`.
    package var language: String
    /// `ReplyKind.rawValue`.
    package var kind: String
    package var text: String
    package var edited: Bool
    package var updated: Date

    package var id: String { language + "/" + kind }
}

/// What makes a reply draft sound like the user: the last messages they sent in the same app, and their writing rules for the app or
/// website and for all apps. `block` is the one function that builds the prompt part for both. Nothing is stored here that screen
/// capture did not store, and text from a denied app, a private window or a denied host is left out of the examples.
package enum ReplyVoice {
    package static let maxExamples = 10
    package static let maxExampleCharacters = 400
    package static let maxExamplesCharacters = 3_000

    // MARK: Prompt part

    /// The text for the reply prompt. Examples come only when `captureEnabled` and the store holds sent messages from `app`. The rules
    /// are the enabled ones in `rules` for the draft's scope (the page's host in a browser, else the app) plus the enabled all-apps
    /// rules. Empty when there are neither examples nor rules.
    package static func block(store: CaptureStore?, captureEnabled: Bool, privacy: CapturePrivacy, app: CaptureApp, windowTitle: String?,
                              url: String?, conversation: String, kind: ReplyKind, rules: [WritingRule] = [], now: Date = Date()) -> String {
        let scope = WritingRuleScope.resolve(bundleId: app.bundleId, url: url)
        var examples: [String] = []
        if captureEnabled, let store {
            examples = self.examples(store.sentMessages(app: app.bundleId), privacy: privacy, app: app, windowTitle: windowTitle, url: url,
                                     conversation: conversation, now: now)
        }
        return text(examples: examples, rules: WritingStyle.block(WritingStyle.enabled(rules, for: scope), scope: scope))
    }

    /// The prompt part from its two inputs, with the examples capped. `rules` is `WritingStyle.block`.
    package static func text(examples: [String], rules: String) -> String {
        var parts: [String] = []
        let rules = rules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rules.isEmpty { parts.append(rules) }
        var lines: [String] = []
        var size = 0
        for example in examples.prefix(maxExamples) {
            let line = "- " + String(example.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxExampleCharacters)).replacingOccurrences(of: "\n", with: "\n  ")
            size += line.count
            if size > maxExamplesCharacters, !lines.isEmpty { break }
            lines.append(line)
        }
        if !lines.isEmpty {
            parts.append("Messages the user really sent in this app, from this thread or these people first. Copy their style, not their content:\n\(lines.joined(separator: "\n"))")
        }
        return parts.joined(separator: "\n\n")
    }

    /// The newest allowed messages, at most `maxExamples`. Messages from the same window (the thread) come first, then messages from
    /// a window or text that names a person from the conversation, then the rest by time.
    package static func examples(_ sent: [SentMessage], privacy: CapturePrivacy, app: CaptureApp, windowTitle: String?, url: String?,
                                 conversation: String, now: Date = Date()) -> [String] {
        let key = windowTitle.map { CaptureStore.windowKey(app: CaptureFloor.canonicalAppID(app.bundleId), title: $0, url: url) }
        let names = ReplyDraft.names(in: conversation).map { $0.lowercased() }
        func rank(_ message: SentMessage) -> Int {
            if let key, CaptureStore.windowKey(app: CaptureFloor.canonicalAppID(message.app.bundleId), title: message.title, url: message.url) == key { return 0 }
            let haystack = (message.title + " " + message.text).lowercased()
            return names.contains { haystack.contains($0) } ? 1 : 2
        }
        let own = CaptureFloor.canonicalAppID(app.bundleId)
        let allowed = sent.filter { CaptureFloor.canonicalAppID($0.app.bundleId) == own && isAllowed($0, privacy: privacy, now: now) && !$0.text.isEmpty }
        let ordered = allowed.enumerated().sorted { (rank($0.element), $0.element.at.timeIntervalSince1970 * -1, $0.offset)
            < (rank($1.element), $1.element.at.timeIntervalSince1970 * -1, $1.offset) }
        return ordered.prefix(maxExamples).map(\.element.text)
    }

    /// Whether a stored message may reach a prompt or rule learning: not from a denied app, a private window or a denied host. A paused or
    /// locked screen does not matter here, because the message was stored before.
    package static func isAllowed(_ message: SentMessage, privacy: CapturePrivacy, now: Date = Date()) -> Bool {
        if let skip = privacy.checkApp(message.app, now: now), blocks(skip) { return false }
        if privacy.isPrivateWindow(app: message.app, title: message.title) { return false }
        if let raw = message.url, !raw.isEmpty {
            if CaptureFloor.isBrowser(message.app.bundleId) {
                if let skip = CaptureFloor.checkURL(bundleId: message.app.bundleId, raw: raw), blocks(skip) { return false }
            } else if let host = URLComponents(string: raw)?.host, CaptureFloor.deniesHost(host) {
                return false
            }
        }
        return true
    }

    private static func blocks(_ skip: CaptureSkip) -> Bool {
        switch skip {
        case .paused, .locked: return false
        default: return true
        }
    }
}

extension CaptureStore {
    /// The apps and websites the user sent messages in, as writing rule scopes: a browser page's host, otherwise the app. For the scope
    /// picker in Settings → Writing style. A window that `ReplyVoice.isAllowed` refuses (a denied app, a private window, a denied host)
    /// adds nothing. Windows are read newest first, at most `windows` of them, and at most `limit` scopes come back.
    package func sentScopes(privacy: CapturePrivacy, windows: Int = 5_000, limit: Int = 200, now: Date = Date()) -> [WritingScopeOption] {
        let sql = """
            SELECT w.app, w.app_name, w.title, w.url FROM capture_draft d JOIN capture_window w ON w.id = d.window_id
            WHERE d.status = 'sent' GROUP BY w.id ORDER BY MAX(d.updated) DESC LIMIT ?
            """
        let rows = (try? database.read { try $0.rows(sql, [Int64(windows)]) }) ?? []
        var seen = Set<WritingRuleScope>()
        var options: [WritingScopeOption] = []
        for row in rows where options.count < limit {
            guard let bundle = row[0] as? String, !bundle.isEmpty else { continue }
            let app = CaptureApp(bundleId: bundle, name: row[1] as? String ?? bundle)
            let url = row[3] as? String
            let window = SentMessage(text: "", app: app, title: row[2] as? String ?? "", url: url, windowId: 0, at: now)
            guard ReplyVoice.isAllowed(window, privacy: privacy, now: now) else { continue }
            let scope = WritingRuleScope.resolve(bundleId: bundle, url: url)
            guard seen.insert(scope).inserted else { continue }
            options.append(WritingScopeOption(scope: scope, name: WritingScopeOption.name(of: scope, appName: app.name)))
        }
        return options
    }

    /// Messages the user sent, newest first. `app` limits them to one bundle id. The text is the redacted text capture stored.
    package func sentMessages(app: String?, limit: Int = 100) -> [SentMessage] {
        var sql = """
            SELECT d.text, w.app, w.app_name, w.title, w.url, w.id, d.updated FROM capture_draft d JOIN capture_window w ON w.id = d.window_id
            WHERE d.status = 'sent'
            """
        var args: [Database.Value] = []
        if let app {
            // A Windows window is stored as `slack.exe`, and a reply draft names the same app `slack`.
            let id = CaptureFloor.canonicalAppID(app)
            sql += " AND lower(w.app) IN (?, ?)"
            args += [id, id + ".exe"]
        }
        sql += " ORDER BY d.updated DESC LIMIT ?"
        args.append(Int64(limit))
        let rows = (try? database.read { try $0.rows(sql, args) }) ?? []
        return rows.map { row in
            let bundle = row[1] as? String ?? ""
            let text = filter.filterOnRead(row[0] as? String ?? "", app: bundle)
            return SentMessage(text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                               app: CaptureApp(bundleId: bundle, name: row[2] as? String ?? bundle), title: row[3] as? String ?? "",
                               url: row[4] as? String, windowId: row[5] as? Int64 ?? 0, at: Date(timeIntervalSince1970: row[6] as? Double ?? 0))
        }
    }
}
