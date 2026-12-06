import Foundation

/// Why the store refused a change.
package enum WritingStyleError: Error, Equatable {
    case empty
    case notFound(String)
    /// The same text is already a rule in that scope.
    case duplicate(WritingRule)
    /// The text matches a rule the user deleted in that scope. Only learning gets this; a rule the user adds by hand is kept.
    case deleted
}

/// The writing rules in `~/.ironpet/writing-style.json`, with tombstones for deleted rules. `WritingStyleAPI` and learning write
/// through it; the UI reads only through the API. Every call reads the file, so two stores over the same file see each other's writes.
/// After each write that saved, the store runs the handlers given to `observe`, on the writing thread and outside its lock.
package final class WritingStyleStore: @unchecked Sendable {
    package init(file: URL) {
        self.file = file
    }

    /// The app's store. Created on first use, which also runs the one-time profile migration.
    package static let shared: WritingStyleStore = {
        let store = WritingStyleStore(file: Paths.root.appendingPathComponent("writing-style.json"))
        store.migrateVoiceProfiles(from: Paths.root.appendingPathComponent("reply-voice.json"))
        return store
    }()

    package let file: URL
    private let lock = NSLock()
    private let observerLock = NSLock()
    private var observers: [@Sendable () -> Void] = []

    /// Runs `handler` after every write that saved, on the thread that wrote. `WritingStyleAPI` forwards it to its `changes` on the
    /// main actor. Handlers live as long as the store.
    package func observe(_ handler: @escaping @Sendable () -> Void) {
        observerLock.lock()
        observers.append(handler)
        observerLock.unlock()
    }

    private func notify() {
        observerLock.lock()
        let handlers = observers
        observerLock.unlock()
        for handler in handlers { handler() }
    }

    private struct Stored: Codable {
        var version = 1
        var rules: [WritingRule] = []
        var deleted: [WritingRuleTombstone] = []
        /// Set once the edited weekly profiles were turned into rules, so the migration runs once.
        var migratedProfiles: Bool?
        /// When the daily learning job last ran.
        var lastLearned: Date?
        /// Per scope (`WritingRuleScope.description`), when learning from sent messages last got an answer for it.
        var learnedSent: [String: Date]?
        /// Per scope, when learning from draft edits last got an answer for it.
        var learnedEdits: [String: Date]?
    }

    // MARK: Reading

    /// Every rule, in the order they were added.
    package func rules() -> [WritingRule] {
        locked { load().rules }
    }

    package func rule(_ id: String) -> WritingRule? {
        rules().first { $0.id == id }
    }

    /// The enabled rules a draft in `scope` follows: that scope's rules first, then the all-apps rules.
    package func enabledRules(for scope: WritingRuleScope) -> [WritingRule] {
        WritingStyle.enabled(rules(), for: scope)
    }

    package func tombstones() -> [WritingRuleTombstone] {
        locked { load().deleted }
    }

    /// Whether `text` matches a rule the user deleted in `scope`. Learning drops such a text before it saves anything.
    package func isDeleted(_ text: String, scope: WritingRuleScope) -> Bool {
        let key = WritingStyle.normalised(text)
        return locked { load().deleted.contains { $0.scope == scope && $0.text == key } }
    }

    // MARK: Changes

    /// Adds a rule. Empty text is refused, and so is text that is already a rule in the scope. A rule from learning (`edits`, `sent`)
    /// whose text matches a tombstone in the scope is refused with `deleted`. A rule the user adds is kept and clears that tombstone,
    /// since the user asked for it again.
    @discardableResult
    package func add(_ text: String, scope: WritingRuleScope, scopeName: String? = nil, source: WritingRuleSource, enabled: Bool = true,
                     now: Date = Date()) throws -> WritingRule {
        let cleaned = WritingStyle.cleaned(text)
        guard !cleaned.isEmpty else { throw WritingStyleError.empty }
        let key = WritingStyle.normalised(cleaned)
        return try write { stored in
            if let existing = stored.rules.first(where: { $0.scope == scope && WritingStyle.normalised($0.text) == key }) {
                throw WritingStyleError.duplicate(existing)
            }
            if stored.deleted.contains(where: { $0.scope == scope && $0.text == key }) {
                guard source == .user else { throw WritingStyleError.deleted }
                stored.deleted.removeAll { $0.scope == scope && $0.text == key }
            }
            let rule = WritingRule(text: cleaned, scope: scope, scopeName: scope.isApp ? scopeName : nil, source: source, enabled: enabled, created: now)
            stored.rules.append(rule)
            return rule
        }
    }

    /// Changes a rule's text and marks it edited, so learning keeps it as written.
    @discardableResult
    package func edit(_ id: String, text: String, now: Date = Date()) throws -> WritingRule {
        let cleaned = WritingStyle.cleaned(text)
        guard !cleaned.isEmpty else { throw WritingStyleError.empty }
        let key = WritingStyle.normalised(cleaned)
        return try change(id) { stored, index in
            let rule = stored.rules[index]
            if let other = stored.rules.first(where: { $0.id != id && $0.scope == rule.scope && WritingStyle.normalised($0.text) == key }) {
                throw WritingStyleError.duplicate(other)
            }
            // The first edit of a learned rule remembers the old text as deleted, so learning does not add it back next to the
            // user's wording.
            let oldKey = WritingStyle.normalised(rule.text)
            if rule.source != .user, !rule.edited, oldKey != key, !stored.deleted.contains(where: { $0.scope == rule.scope && $0.text == oldKey }) {
                stored.deleted.append(WritingRuleTombstone(id: rule.id, scope: rule.scope, text: oldKey, deleted: now))
            }
            stored.rules[index].text = cleaned
            stored.rules[index].edited = true
            stored.rules[index].updated = now
        }
    }

    /// Turns a rule on or off. Off keeps it in the list and out of prompts.
    @discardableResult
    package func setEnabled(_ id: String, _ enabled: Bool, now: Date = Date()) throws -> WritingRule {
        try change(id) { stored, index in
            guard stored.rules[index].enabled != enabled else { return }
            stored.rules[index].enabled = enabled
            stored.rules[index].updated = now
        }
    }

    /// Deletes a rule and keeps its scope and normalised text as a tombstone, so learning does not add it again.
    package func delete(_ id: String, now: Date = Date()) throws {
        try write { stored in
            guard let index = stored.rules.firstIndex(where: { $0.id == id }) else { throw WritingStyleError.notFound(id) }
            let rule = stored.rules.remove(at: index)
            let key = WritingStyle.normalised(rule.text)
            stored.deleted.removeAll { $0.scope == rule.scope && $0.text == key }
            stored.deleted.append(WritingRuleTombstone(id: rule.id, scope: rule.scope, text: key, deleted: now))
        }
    }

    /// Replaces the learned rules of one scope with `texts`, in one write. Only rules from `source` that are enabled and not edited are
    /// replaced: rules the user added, edited or switched off stay as they are. A replaceable rule whose text comes back keeps its id
    /// and dates. A text that is empty, matches a tombstone in the scope or is already a rule there is dropped, with one exception: a
    /// text from edits that is an enabled, unedited observed rule takes that rule over, which keeps its id and becomes "learned from
    /// edits". The user's own changes say more than what the messages showed. Saves and announces only when the rules changed.
    /// Returns the scope's rules from `source` after the write.
    @discardableResult
    package func replaceLearned(_ texts: [String], scope: WritingRuleScope, scopeName: String? = nil, source: WritingRuleSource,
                                now: Date = Date()) throws -> [WritingRule] {
        var changed = false
        let result: [WritingRule] = try locked {
            var stored = load()
            let before = stored.rules
            let replaceable = { (rule: WritingRule) in rule.scope == scope && rule.source == source && rule.enabled && !rule.edited }
            var wanted: [(text: String, key: String)] = []
            for text in texts {
                let cleaned = WritingStyle.cleaned(text)
                let key = WritingStyle.normalised(cleaned)
                guard !cleaned.isEmpty, !wanted.contains(where: { $0.key == key }),
                      !stored.deleted.contains(where: { $0.scope == scope && $0.text == key }) else { continue }
                wanted.append((cleaned, key))
            }
            let keys = Set(wanted.map(\.key))
            stored.rules.removeAll { replaceable($0) && !keys.contains(WritingStyle.normalised($0.text)) }
            if source == .edits {
                for index in stored.rules.indices where stored.rules[index].scope == scope && stored.rules[index].source == .sent
                    && stored.rules[index].enabled && !stored.rules[index].edited && keys.contains(WritingStyle.normalised(stored.rules[index].text)) {
                    stored.rules[index].source = .edits
                    stored.rules[index].updated = now
                }
            }
            for item in wanted where !stored.rules.contains(where: { $0.scope == scope && WritingStyle.normalised($0.text) == item.key }) {
                stored.rules.append(WritingRule(text: item.text, scope: scope, scopeName: scope.isApp ? scopeName : nil, source: source, created: now))
            }
            if stored.rules != before {
                try save(stored)
                changed = true
            }
            return stored.rules.filter { $0.scope == scope && $0.source == source }
        }
        if changed { notify() }
        return result
    }

    // MARK: Learning job

    /// When the daily learning job last ran, or nil before the first run.
    package func lastLearningRun() -> Date? {
        locked { load().lastLearned }
    }

    /// Records a learning run. No rule changes, so nothing is announced.
    package func setLastLearningRun(_ date: Date) throws {
        try locked {
            var stored = load()
            stored.lastLearned = date
            try save(stored)
        }
    }

    /// Per scope, when learning from sent messages last got an answer for it. A scope missing here was never answered.
    package func sentCursors() -> [WritingRuleScope: Date] {
        cursors(\.learnedSent)
    }

    /// Records that learning from sent messages got an answer for `scope`. No rule changes, so nothing is announced.
    package func setSentCursor(_ scope: WritingRuleScope, _ date: Date) throws {
        try setCursor(\.learnedSent, scope, date)
    }

    /// Per scope, when learning from draft edits last got an answer for it. A scope missing here was never answered.
    package func editCursors() -> [WritingRuleScope: Date] {
        cursors(\.learnedEdits)
    }

    /// Records that learning from draft edits got an answer for `scope`. No rule changes, so nothing is announced.
    package func setEditCursor(_ scope: WritingRuleScope, _ date: Date) throws {
        try setCursor(\.learnedEdits, scope, date)
    }

    private func cursors(_ field: KeyPath<Stored, [String: Date]?>) -> [WritingRuleScope: Date] {
        locked {
            var out: [WritingRuleScope: Date] = [:]
            for (key, date) in load()[keyPath: field] ?? [:] {
                if let scope = WritingRuleScope(stored: key) { out[scope] = date }
            }
            return out
        }
    }

    private func setCursor(_ field: WritableKeyPath<Stored, [String: Date]?>, _ scope: WritingRuleScope, _ date: Date) throws {
        try locked {
            var stored = load()
            stored[keyPath: field] = (stored[keyPath: field] ?? [:]).merging([scope.description: date]) { _, new in new }
            try save(stored)
        }
    }

    // MARK: Migration

    /// Turns each edited weekly profile in `reply-voice.json` into one rule for all apps, added by the user, once. Unedited profiles
    /// are dropped: learning writes per-app rules instead. Later runs do nothing, even when the old file changes.
    package func migrateVoiceProfiles(from legacy: URL, now: Date = Date()) {
        let saved: Bool = locked {
            var stored = load()
            guard stored.migratedProfiles != true else { return false }
            for profile in Self.editedProfiles(at: legacy) {
                let text = WritingStyle.cleaned(profile.text)
                let key = WritingStyle.normalised(text)
                guard !text.isEmpty, !stored.rules.contains(where: { $0.scope == .all && WritingStyle.normalised($0.text) == key }) else { continue }
                stored.rules.append(WritingRule(text: text, scope: .all, source: .user, created: profile.updated, updated: now))
            }
            stored.migratedProfiles = true
            return (try? save(stored)) != nil
        }
        if saved { notify() }
    }

    private static func editedProfiles(at url: URL) -> [VoiceProfile] {
        struct Legacy: Decodable { var profiles: [VoiceProfile]? }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let profiles = (try? decoder.decode(Legacy.self, from: data))?.profiles ?? []
        return profiles.filter(\.edited).sorted { ($0.language, $0.kind) < ($1.language, $1.kind) }
    }

    // MARK: File

    private func change(_ id: String, _ body: (inout Stored, Int) throws -> Void) throws -> WritingRule {
        var changed = false
        let rule: WritingRule = try locked {
            var stored = load()
            guard let index = stored.rules.firstIndex(where: { $0.id == id }) else { throw WritingStyleError.notFound(id) }
            let before = stored.rules[index]
            try body(&stored, index)
            if stored.rules[index] != before {
                try save(stored)
                changed = true
            }
            return stored.rules[index]
        }
        if changed { notify() }
        return rule
    }

    /// Loads, runs `body` and saves under the lock, then notifies observers. Nothing is saved or announced when `body` throws.
    private func write<T>(_ body: (inout Stored) throws -> T) throws -> T {
        let result: T = try locked {
            var stored = load()
            let result = try body(&stored)
            try save(stored)
            return result
        }
        notify()
        return result
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// A file that does not decode reads as empty. Rules that do not decode are skipped one by one, so one bad entry loses only itself.
    private func load() -> Stored {
        guard let data = try? Data(contentsOf: file) else { return Stored() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let stored = try? decoder.decode(Stored.self, from: data) { return stored }
        struct Loose: Decodable {
            var rules: [Lossy<WritingRule>]?
            var deleted: [Lossy<WritingRuleTombstone>]?
            var migratedProfiles: Bool?
            var lastLearned: Date?
            var learnedSent: [String: Date]?
            var learnedEdits: [String: Date]?
        }
        guard let loose = try? decoder.decode(Loose.self, from: data) else { return Stored() }
        return Stored(rules: (loose.rules ?? []).compactMap(\.value), deleted: (loose.deleted ?? []).compactMap(\.value),
                      migratedProfiles: loose.migratedProfiles, lastLearned: loose.lastLearned, learnedSent: loose.learnedSent,
                      learnedEdits: loose.learnedEdits)
    }

    private func save(_ stored: Stored) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stored)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

private struct Lossy<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

extension WritingRuleScope {
    package var isApp: Bool {
        if case .app = self { return true }
        return false
    }
}
