import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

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

/// A short description of how the user writes in one language and one kind of conversation. The weekly job writes it. The user can edit
/// it in Settings, and an edited profile is never overwritten by the job.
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

/// What makes a reply draft sound like the user: the last messages they sent in the same app, and a profile per language and kind.
/// `block` is the one function that builds the prompt part for both. Nothing is stored here that screen capture did not store, and
/// text from a denied app, a private window or a denied host is left out of both parts.
package enum ReplyVoice {
    package static let maxExamples = 10
    package static let maxExampleCharacters = 400
    package static let maxExamplesCharacters = 3_000
    package static let maxProfileCharacters = 1_200
    /// A profile needs at least this many sent messages in its language and kind.
    package static let minMessagesForProfile = 5
    /// Most messages per language and kind that go to the job.
    package static let maxMessagesPerGroup = 40
    package static let jobInterval: TimeInterval = 7 * 24 * 3600
    /// The job's answer must come back in this time, so a slow agent does not hold the next run.
    package static let jobTimeout: TimeInterval = 90

    // MARK: Prompt part

    /// The text for the reply prompt. Examples come only when `captureEnabled` and the store holds sent messages from `app`. The profile
    /// comes from the stored (possibly edited) profile for the conversation's language and `kind`. Empty when there is neither.
    package static func block(store: CaptureStore?, captureEnabled: Bool, privacy: CapturePrivacy, app: CaptureApp, windowTitle: String?,
                              url: String?, conversation: String, kind: ReplyKind, profiles: [VoiceProfile]? = nil, now: Date = Date()) -> String {
        let language = self.language(of: conversation)
        let profile = (profiles ?? Self.profiles()).first { $0.language == language && $0.kind == kind.rawValue }?.text
        var examples: [String] = []
        if captureEnabled, let store {
            examples = self.examples(store.sentMessages(app: app.bundleId), privacy: privacy, app: app, windowTitle: windowTitle, url: url,
                                     conversation: conversation, now: now)
        }
        return text(examples: examples, profile: profile)
    }

    /// The prompt part from its two inputs, with the sizes capped.
    package static func text(examples: [String], profile: String?) -> String {
        var parts: [String] = []
        if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty {
            parts.append("How the user writes (a profile of their messages in this language and kind of conversation):\n\(String(profile.prefix(maxProfileCharacters)))")
        }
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
        let key = windowTitle.map { CaptureStore.windowKey(app: app.bundleId, title: $0, url: url) }
        let names = ReplyDraft.names(in: conversation).map { $0.lowercased() }
        func rank(_ message: SentMessage) -> Int {
            if let key, CaptureStore.windowKey(app: message.app.bundleId, title: message.title, url: message.url) == key { return 0 }
            let haystack = (message.title + " " + message.text).lowercased()
            return names.contains { haystack.contains($0) } ? 1 : 2
        }
        let allowed = sent.filter { $0.app.bundleId == app.bundleId && isAllowed($0, privacy: privacy, now: now) && !$0.text.isEmpty }
        let ordered = allowed.enumerated().sorted { (rank($0.element), $0.element.at.timeIntervalSince1970 * -1, $0.offset)
            < (rank($1.element), $1.element.at.timeIntervalSince1970 * -1, $1.offset) }
        return ordered.prefix(maxExamples).map(\.element.text)
    }

    /// Whether a stored message may reach a prompt or a profile: not from a denied app, a private window or a denied host. A paused or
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

    // MARK: Language and kind

    /// A two-letter language code of the text. `en` when the system cannot tell.
    package static func language(of text: String) -> String {
        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(2_000)))
        if let code = recognizer.dominantLanguage?.rawValue { return String(code.prefix(2)).lowercased() }
        #endif
        return "en"
    }

    /// The kind of conversation a sent message belongs to, from its app and address. The context-kind detection replaces this when it lands.
    package static func kind(of message: SentMessage) -> ReplyKind {
        let id = message.app.bundleId.lowercased()
        let host = message.url.flatMap { URLComponents(string: $0)?.host?.lowercased() } ?? ""
        if id.contains("slack") || host.hasSuffix("slack.com") { return .slack }
        let mail = ["mail", "outlook", "spark", "airmail", "superhuman"]
        if mail.contains(where: id.contains) || host.hasPrefix("mail.") || host.contains("outlook") { return .email }
        return .standard
    }

    package struct Group: Hashable, Sendable {
        package var language: String
        package var kind: ReplyKind
    }

    /// Allowed messages grouped by language and kind, newest first, at most `maxMessagesPerGroup` each.
    package static func groups(_ sent: [SentMessage], privacy: CapturePrivacy, now: Date = Date()) -> [Group: [String]] {
        var out: [Group: [String]] = [:]
        for message in sent.sorted(by: { $0.at > $1.at }) where isAllowed(message, privacy: privacy, now: now) && !message.text.isEmpty {
            let group = Group(language: language(of: message.text), kind: kind(of: message))
            if out[group, default: []].count < maxMessagesPerGroup { out[group, default: []].append(message.text) }
        }
        return out
    }

    // MARK: Weekly job

    /// What the job asks the agent for one group. The agent has no tools and answers the profile only.
    package static func jobPrompt(group: Group, messages: [String]) -> String {
        let list = messages.map { "- " + String($0.prefix(maxExampleCharacters)).replacingOccurrences(of: "\n", with: "\n  ") }.joined(separator: "\n")
        return """
            Below are messages one person sent in \(group.kind.label) conversations, in the language with code "\(group.language)". \
            Describe how this person writes, so someone else can write a message that sounds like them. Do not use tools.
            Answer with one line each, in this order and nothing else:
            Greeting: how they open, or that they do not
            Length: typical words per message
            Emoji: which ones and how often, or none
            Punctuation: capitalisation, full stops, exclamation marks, ellipses
            Sign-off: how they close, or that they do not
            Common phrases: up to five phrases or words they repeat
            Keep it under 600 characters. Describe the style only. Do not quote names, numbers or private details.

            <messages>
            \(list)
            </messages>
            """
    }

    /// The profile from the agent's answer, or nil when the answer is empty.
    package static func cleanedProfile(_ answer: String) -> String? {
        let text = ReplyDraft.cleaned(answer)
        return text.isEmpty ? nil : String(text.prefix(maxProfileCharacters))
    }

    package typealias Runner = @Sendable (String) async -> Result<String, ReflectionError>

    /// Whether the weekly job is due.
    package static func isDue(now: Date = Date()) -> Bool {
        guard let last = lastRun() else { return true }
        return now.timeIntervalSince(last) >= jobInterval
    }

    /// Writes a profile for each group with enough messages. A profile the user edited is kept as it is. A group whose run failed keeps
    /// its old profile. Returns the groups that got a new profile.
    @discardableResult
    package static func runJob(store: CaptureStore, privacy: CapturePrivacy, runner: Runner, now: Date = Date()) async -> [Group] {
        let grouped = groups(store.sentMessages(app: nil, limit: 1_000), privacy: privacy, now: now)
        var written: [Group] = []
        for (group, messages) in grouped.sorted(by: { ($0.key.language, $0.key.kind.rawValue) < ($1.key.language, $1.key.kind.rawValue) })
        where messages.count >= minMessagesForProfile {
            if profiles().first(where: { $0.language == group.language && $0.kind == group.kind.rawValue })?.edited == true { continue }
            guard case .success(let answer) = await runner(jobPrompt(group: group, messages: messages)), let text = cleanedProfile(answer) else { continue }
            setGenerated(language: group.language, kind: group.kind, text: text, now: now)
            written.append(group)
        }
        setLastRun(now)
        return written
    }

    // MARK: Storage

    /// `~/.ironpet/reply-voice.json`. Tests point it at a temp file.
    nonisolated(unsafe) package static var file = Paths.root.appendingPathComponent("reply-voice.json")
    private static let lock = NSLock()

    private struct Stored: Codable {
        var profiles: [VoiceProfile] = []
        var lastRun: Date?
    }

    private static func load() -> Stored {
        guard let data = try? Data(contentsOf: file) else { return Stored() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Stored.self, from: data)) ?? Stored()
    }

    private static func save(_ stored: Stored) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// The stored profiles, sorted by language and kind.
    package static func profiles() -> [VoiceProfile] {
        lock.lock()
        defer { lock.unlock() }
        return load().profiles.sorted { ($0.language, $0.kind) < ($1.language, $1.kind) }
    }

    package static func lastRun() -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return load().lastRun
    }

    private static func setLastRun(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        var stored = load()
        stored.lastRun = date
        save(stored)
    }

    private static func setGenerated(language: String, kind: ReplyKind, text: String, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        var stored = load()
        stored.profiles.removeAll { $0.language == language && $0.kind == kind.rawValue }
        stored.profiles.append(VoiceProfile(language: language, kind: kind.rawValue, text: text, edited: false, updated: now))
        save(stored)
    }

    /// Saves the user's edit. The next prompt uses this text and the job leaves the profile alone. Empty text removes the profile, so the
    /// job writes a new one.
    package static func edit(language: String, kind: String, text: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        var stored = load()
        stored.profiles.removeAll { $0.language == language && $0.kind == kind }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            stored.profiles.append(VoiceProfile(language: language, kind: kind, text: String(trimmed.prefix(maxProfileCharacters)), edited: true, updated: now))
        }
        save(stored)
    }

    /// Deletes every stored profile.
    package static func clearProfiles() {
        lock.lock()
        defer { lock.unlock() }
        var stored = load()
        stored.profiles = []
        save(stored)
    }
}

extension CaptureStore {
    /// Messages the user sent, newest first. `app` limits them to one bundle id. The text is the redacted text capture stored.
    package func sentMessages(app: String?, limit: Int = 100) -> [SentMessage] {
        var sql = """
            SELECT d.text, w.app, w.app_name, w.title, w.url, w.id, d.updated FROM capture_draft d JOIN capture_window w ON w.id = d.window_id
            WHERE d.status = 'sent'
            """
        var args: [Database.Value] = []
        if let app { sql += " AND w.app = ?"; args.append(app) }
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
