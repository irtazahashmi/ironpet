import Foundation
import IronPetKit

/// Why the store refused a change.
package enum WritingStyleError: Error, Equatable {
    case empty
    case notFound(String)
    /// The same text is already a rule in that scope.
    case duplicate(WritingRule)
    /// The text matches a rule the user deleted in that scope. Only learning gets this; a rule the user adds by hand is kept.
    case deleted
}

/// The writing rules in `ironpet.db`, with tombstones for deleted rules and daily learning cursors.
/// `WritingStyleAPI` and learning write through it; the UI reads only through the API.
/// After each write that saved, the store runs the handlers given to `observe`, on the writing thread and outside the transaction.
// @unchecked Sendable: `database` is thread-safe (`Database` serialises writes), and `observers` is guarded by `observerLock`.
package final class WritingStyleStore: @unchecked Sendable {
    /// The app's store. Replaced once at launch on the main actor when `ironpet.db` opens.
    // nonisolated(unsafe): set once at launch on the main actor before concurrent readers start.
    package nonisolated(unsafe) static var shared: WritingStyleStore = WritingStyleStore()

    package static let migrations: [Database.Migration] = [
        .init(652, "writing style: rules, tombstones and learning cursors", sql: """
            CREATE TABLE IF NOT EXISTS writing_rules (
                id TEXT PRIMARY KEY,
                text TEXT NOT NULL,
                scope TEXT NOT NULL,
                scope_name TEXT,
                source TEXT NOT NULL,
                enabled INTEGER NOT NULL,
                edited INTEGER NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                position INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS writing_rule_tombstones (
                id TEXT NOT NULL,
                scope TEXT NOT NULL,
                text TEXT NOT NULL,
                deleted_at REAL NOT NULL,
                PRIMARY KEY (scope, text)
            );
            CREATE TABLE IF NOT EXISTS writing_style_state (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """),
    ]

    package let database: Database
    private let observerLock = NSLock()
    private var observers: [@Sendable () -> Void] = []

    package init(database: Database) {
        self.database = database
    }

    /// An in-memory store, for previews and tests that do not need a file on disk.
    package convenience init() {
        self.init(database: Database.open(path: nil, migrations: Self.migrations).database)
    }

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

    private static let migratedProfilesKey = "migrated_profiles"
    private static let lastLearnedKey = "last_learned"
    private static let learnedSentPrefix = "learned_sent:"
    private static let learnedEditsPrefix = "learned_edits:"

    // MARK: Reading

    /// Every rule, in the order they were added.
    package func rules() -> [WritingRule] {
        (try? database.read { try Self.loadRules($0) }) ?? []
    }

    package func rule(_ id: String) -> WritingRule? {
        rules().first { $0.id == id }
    }

    /// The enabled rules a draft in `scope` follows: that scope's rules first, then the all-apps rules.
    package func enabledRules(for scope: WritingRuleScope) -> [WritingRule] {
        WritingStyle.enabled(rules(), for: scope)
    }

    package func tombstones() -> [WritingRuleTombstone] {
        (try? database.read { try Self.loadTombstones($0) }) ?? []
    }

    /// Whether `text` matches a rule the user deleted in `scope`. Learning drops such a text before it saves anything.
    package func isDeleted(_ text: String, scope: WritingRuleScope) -> Bool {
        let key = WritingStyle.normalised(text)
        return (try? database.read { db -> Bool in
            let rows = try db.rows(
                "SELECT 1 FROM writing_rule_tombstones WHERE scope = ? AND text = ? LIMIT 1",
                [scope.description, key]
            )
            return !rows.isEmpty
        }) ?? false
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
        let rule: WritingRule = try database.write { db in
            let existingRules = try Self.loadRules(db)
            if let existing = existingRules.first(where: { $0.scope == scope && WritingStyle.normalised($0.text) == key }) {
                throw WritingStyleError.duplicate(existing)
            }
            let deleted = try Self.loadTombstones(db)
            if deleted.contains(where: { $0.scope == scope && $0.text == key }) {
                guard source == .user else { throw WritingStyleError.deleted }
                try db.execute("DELETE FROM writing_rule_tombstones WHERE scope = ? AND text = ?", [scope.description, key])
            }
            let nextPos = try Self.nextPosition(db)
            let rule = WritingRule(text: cleaned, scope: scope, scopeName: scope.isApp ? scopeName : nil, source: source, enabled: enabled, created: now)
            try Self.insertRule(rule, position: nextPos, in: db)
            return rule
        }
        notify()
        return rule
    }

    /// Changes a rule's text and marks it edited, so learning keeps it as written.
    @discardableResult
    package func edit(_ id: String, text: String, now: Date = Date()) throws -> WritingRule {
        let cleaned = WritingStyle.cleaned(text)
        guard !cleaned.isEmpty else { throw WritingStyleError.empty }
        let key = WritingStyle.normalised(cleaned)
        var changed = false
        let updated: WritingRule = try database.write { db in
            let existingRules = try Self.loadRules(db)
            guard var rule = existingRules.first(where: { $0.id == id }) else { throw WritingStyleError.notFound(id) }
            if let other = existingRules.first(where: { $0.id != id && $0.scope == rule.scope && WritingStyle.normalised($0.text) == key }) {
                throw WritingStyleError.duplicate(other)
            }
            let before = rule
            // The first edit of a learned rule remembers the old text as deleted, so learning does not add it back next to the
            // user's wording.
            let oldKey = WritingStyle.normalised(rule.text)
            if rule.source != .user, !rule.edited, oldKey != key {
                try Self.upsertTombstone(WritingRuleTombstone(id: rule.id, scope: rule.scope, text: oldKey, deleted: now), in: db)
            }
            rule.text = cleaned
            rule.edited = true
            rule.updated = now
            if rule != before {
                try db.execute(
                    "UPDATE writing_rules SET text = ?, edited = ?, updated_at = ? WHERE id = ?",
                    [rule.text, rule.edited ? 1 : 0, rule.updated.timeIntervalSince1970, rule.id]
                )
                changed = true
            }
            return rule
        }
        if changed { notify() }
        return updated
    }

    /// Turns a rule on or off. Off keeps it in the list and out of prompts.
    @discardableResult
    package func setEnabled(_ id: String, _ enabled: Bool, now: Date = Date()) throws -> WritingRule {
        var changed = false
        let updated: WritingRule = try database.write { db in
            let existingRules = try Self.loadRules(db)
            guard var rule = existingRules.first(where: { $0.id == id }) else { throw WritingStyleError.notFound(id) }
            guard rule.enabled != enabled else { return rule }
            rule.enabled = enabled
            rule.updated = now
            try db.execute(
                "UPDATE writing_rules SET enabled = ?, updated_at = ? WHERE id = ?",
                [enabled ? 1 : 0, now.timeIntervalSince1970, id]
            )
            changed = true
            return rule
        }
        if changed { notify() }
        return updated
    }

    /// Deletes a rule and keeps its scope and normalised text as a tombstone, so learning does not add it again.
    package func delete(_ id: String, now: Date = Date()) throws {
        try database.write { db in
            let existingRules = try Self.loadRules(db)
            guard let rule = existingRules.first(where: { $0.id == id }) else { throw WritingStyleError.notFound(id) }
            try db.execute("DELETE FROM writing_rules WHERE id = ?", [id])
            let key = WritingStyle.normalised(rule.text)
            try Self.upsertTombstone(WritingRuleTombstone(id: rule.id, scope: rule.scope, text: key, deleted: now), in: db)
        }
        notify()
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
        let result: [WritingRule] = try database.write { db in
            var rules = try Self.loadRules(db)
            let before = rules
            let deleted = try Self.loadTombstones(db)
            let replaceable = { (rule: WritingRule) in rule.scope == scope && rule.source == source && rule.enabled && !rule.edited }
            var wanted: [(text: String, key: String)] = []
            for text in texts {
                let cleaned = WritingStyle.cleaned(text)
                let key = WritingStyle.normalised(cleaned)
                guard !cleaned.isEmpty, !wanted.contains(where: { $0.key == key }),
                      !deleted.contains(where: { $0.scope == scope && $0.text == key }) else { continue }
                wanted.append((cleaned, key))
            }
            let keys = Set(wanted.map(\.key))
            rules.removeAll { replaceable($0) && !keys.contains(WritingStyle.normalised($0.text)) }
            if source == .edits {
                for index in rules.indices where rules[index].scope == scope && rules[index].source == .sent
                    && rules[index].enabled && !rules[index].edited && keys.contains(WritingStyle.normalised(rules[index].text)) {
                    rules[index].source = .edits
                    rules[index].updated = now
                }
            }
            for item in wanted where !rules.contains(where: { $0.scope == scope && WritingStyle.normalised($0.text) == item.key }) {
                rules.append(WritingRule(text: item.text, scope: scope, scopeName: scope.isApp ? scopeName : nil, source: source, created: now))
            }
            if rules != before {
                try Self.replaceAllRules(rules, in: db)
                changed = true
            }
            return rules.filter { $0.scope == scope && $0.source == source }
        }
        if changed { notify() }
        return result
    }

    // MARK: Learning job

    /// When the daily learning job last ran, or nil before the first run.
    package func lastLearningRun() -> Date? {
        (try? database.read { db -> Date? in
            guard let raw = try Self.stateValue(Self.lastLearnedKey, in: db), let seconds = Double(raw) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }) ?? nil
    }

    /// Records a learning run. No rule changes, so nothing is announced.
    package func setLastLearningRun(_ date: Date) throws {
        try database.write { db in
            try Self.setStateValue(Self.lastLearnedKey, String(date.timeIntervalSince1970), in: db)
        }
    }

    /// Per scope, when learning from sent messages last got an answer for it. A scope missing here was never answered.
    package func sentCursors() -> [WritingRuleScope: Date] {
        cursors(prefix: Self.learnedSentPrefix)
    }

    /// Records that learning from sent messages got an answer for `scope`. No rule changes, so nothing is announced.
    package func setSentCursor(_ scope: WritingRuleScope, _ date: Date) throws {
        try setCursor(prefix: Self.learnedSentPrefix, scope, date)
    }

    /// Per scope, when learning from draft edits last got an answer for it. A scope missing here was never answered.
    package func editCursors() -> [WritingRuleScope: Date] {
        cursors(prefix: Self.learnedEditsPrefix)
    }

    /// Records that learning from draft edits got an answer for `scope`. No rule changes, so nothing is announced.
    package func setEditCursor(_ scope: WritingRuleScope, _ date: Date) throws {
        try setCursor(prefix: Self.learnedEditsPrefix, scope, date)
    }

    private func cursors(prefix: String) -> [WritingRuleScope: Date] {
        (try? database.read { db -> [WritingRuleScope: Date] in
            let rows = try db.rows("SELECT key, value FROM writing_style_state WHERE key LIKE ?", [prefix + "%"])
            var out: [WritingRuleScope: Date] = [:]
            for row in rows {
                guard let key = row[0] as? String, key.hasPrefix(prefix),
                      let raw = row[1] as? String, let seconds = Double(raw),
                      let scope = WritingRuleScope(stored: String(key.dropFirst(prefix.count))) else { continue }
                out[scope] = Date(timeIntervalSince1970: seconds)
            }
            return out
        }) ?? [:]
    }

    private func setCursor(prefix: String, _ scope: WritingRuleScope, _ date: Date) throws {
        try database.write { db in
            try Self.setStateValue(prefix + scope.description, String(date.timeIntervalSince1970), in: db)
        }
    }

    // MARK: Legacy migration

    /// Turns each edited weekly profile in `reply-voice.json` into one rule for all apps, added by the user, once. Unedited profiles
    /// are dropped: learning writes per-app rules instead. Later runs do nothing, even when the old file changes.
    package func migrateVoiceProfiles(from legacy: URL, now: Date = Date()) {
        let saved: Bool = (try? database.write { db -> Bool in
            guard try Self.stateValue(Self.migratedProfilesKey, in: db) != "1" else { return false }
            var existing = try Self.loadRules(db)
            var nextPos = try Self.nextPosition(db)
            for profile in Self.editedProfiles(at: legacy) {
                let text = WritingStyle.cleaned(profile.text)
                let key = WritingStyle.normalised(text)
                guard !text.isEmpty, !existing.contains(where: { $0.scope == .all && WritingStyle.normalised($0.text) == key }) else { continue }
                let rule = WritingRule(text: text, scope: .all, source: .user, created: profile.updated, updated: now)
                try Self.insertRule(rule, position: nextPos, in: db)
                existing.append(rule)
                nextPos += 1
            }
            try Self.setStateValue(Self.migratedProfilesKey, "1", in: db)
            return true
        }) ?? false
        if saved { notify() }
    }

    /// Imports an old `~/.ironpet/writing-style.json` file into the database, preserving ids, dates, tombstones, and cursors.
    /// Idempotent: skips rules whose id or normalised (scope, text) already exists in the database.
    @discardableResult
    package func importLegacyJSON(from url: URL) throws -> Bool {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stored: LegacyStored
        if let decoded = try? decoder.decode(LegacyStored.self, from: data) {
            stored = decoded
        } else {
            let loose = try decoder.decode(LegacyLoose.self, from: data)
            stored = LegacyStored(
                rules: (loose.rules ?? []).compactMap(\.value),
                deleted: (loose.deleted ?? []).compactMap(\.value),
                migratedProfiles: loose.migratedProfiles,
                lastLearned: loose.lastLearned,
                learnedSent: loose.learnedSent,
                learnedEdits: loose.learnedEdits
            )
        }
        try database.write { db in
            var existing = try Self.loadRules(db)
            var nextPos = try Self.nextPosition(db)
            for rule in stored.rules {
                let key = WritingStyle.normalised(rule.text)
                guard !existing.contains(where: { $0.id == rule.id || ($0.scope == rule.scope && WritingStyle.normalised($0.text) == key) }) else { continue }
                try Self.insertRule(rule, position: nextPos, in: db)
                existing.append(rule)
                nextPos += 1
            }
            for tombstone in stored.deleted {
                try Self.upsertTombstone(tombstone, in: db)
            }
            if stored.migratedProfiles == true {
                try Self.setStateValue(Self.migratedProfilesKey, "1", in: db)
            }
            if let last = stored.lastLearned {
                try Self.setStateValue(Self.lastLearnedKey, String(last.timeIntervalSince1970), in: db)
            }
            for (scope, date) in stored.learnedSent ?? [:] {
                try Self.setStateValue(Self.learnedSentPrefix + scope, String(date.timeIntervalSince1970), in: db)
            }
            for (scope, date) in stored.learnedEdits ?? [:] {
                try Self.setStateValue(Self.learnedEditsPrefix + scope, String(date.timeIntervalSince1970), in: db)
            }
        }
        notify()
        return true
    }

    private struct LegacyStored: Decodable {
        var rules: [WritingRule] = []
        var deleted: [WritingRuleTombstone] = []
        var migratedProfiles: Bool?
        var lastLearned: Date?
        var learnedSent: [String: Date]?
        var learnedEdits: [String: Date]?
    }

    private struct LegacyLoose: Decodable {
        var rules: [Lossy<WritingRule>]?
        var deleted: [Lossy<WritingRuleTombstone>]?
        var migratedProfiles: Bool?
        var lastLearned: Date?
        var learnedSent: [String: Date]?
        var learnedEdits: [String: Date]?
    }

    private static func editedProfiles(at url: URL) -> [VoiceProfile] {
        struct Legacy: Decodable { var profiles: [VoiceProfile]? }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let profiles = (try? decoder.decode(Legacy.self, from: data))?.profiles ?? []
        return profiles.filter(\.edited).sorted { ($0.language, $0.kind) < ($1.language, $1.kind) }
    }

    // MARK: SQLite helpers

    private static func loadRules(_ db: Database.Connection) throws -> [WritingRule] {
        let rows = try db.rows(
            "SELECT id, text, scope, scope_name, source, enabled, edited, created_at, updated_at FROM writing_rules ORDER BY position ASC"
        )
        return rows.compactMap { row in
            guard let id = row[0] as? String,
                  let text = row[1] as? String,
                  let scopeRaw = row[2] as? String,
                  let scope = WritingRuleScope(stored: scopeRaw),
                  let sourceRaw = row[4] as? String,
                  let source = WritingRuleSource(rawValue: sourceRaw),
                  let enabledInt = row[5] as? Int64,
                  let editedInt = row[6] as? Int64,
                  let createdAt = row[7] as? Double,
                  let updatedAt = row[8] as? Double else { return nil }
            return WritingRule(
                id: id,
                text: text,
                scope: scope,
                scopeName: row[3] as? String,
                source: source,
                enabled: enabledInt != 0,
                edited: editedInt != 0,
                created: Date(timeIntervalSince1970: createdAt),
                updated: Date(timeIntervalSince1970: updatedAt)
            )
        }
    }

    private static func loadTombstones(_ db: Database.Connection) throws -> [WritingRuleTombstone] {
        let rows = try db.rows("SELECT id, scope, text, deleted_at FROM writing_rule_tombstones")
        return rows.compactMap { row in
            guard let id = row[0] as? String,
                  let scopeRaw = row[1] as? String,
                  let scope = WritingRuleScope(stored: scopeRaw),
                  let text = row[2] as? String,
                  let deletedAt = row[3] as? Double else { return nil }
            return WritingRuleTombstone(id: id, scope: scope, text: text, deleted: Date(timeIntervalSince1970: deletedAt))
        }
    }

    private static func nextPosition(_ db: Database.Connection) throws -> Int {
        let rows = try db.rows("SELECT COALESCE(MAX(position), -1) + 1 FROM writing_rules")
        return Int((rows.first?.first as? Int64) ?? 0)
    }

    private static func insertRule(_ rule: WritingRule, position: Int, in db: Database.Connection) throws {
        try db.execute(
            "INSERT INTO writing_rules (id, text, scope, scope_name, source, enabled, edited, created_at, updated_at, position) " +
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [rule.id, rule.text, rule.scope.description, rule.scopeName, rule.source.rawValue,
             rule.enabled ? 1 : 0, rule.edited ? 1 : 0, rule.created.timeIntervalSince1970, rule.updated.timeIntervalSince1970, position]
        )
    }

    private static func replaceAllRules(_ rules: [WritingRule], in db: Database.Connection) throws {
        try db.execute("DELETE FROM writing_rules")
        for (index, rule) in rules.enumerated() {
            try insertRule(rule, position: index, in: db)
        }
    }

    private static func upsertTombstone(_ tombstone: WritingRuleTombstone, in db: Database.Connection) throws {
        try db.execute(
            "INSERT INTO writing_rule_tombstones (id, scope, text, deleted_at) VALUES (?, ?, ?, ?) " +
            "ON CONFLICT(scope, text) DO UPDATE SET id = excluded.id, deleted_at = excluded.deleted_at",
            [tombstone.id, tombstone.scope.description, tombstone.text, tombstone.deleted.timeIntervalSince1970]
        )
    }

    private static func stateValue(_ key: String, in db: Database.Connection) throws -> String? {
        let rows = try db.rows("SELECT value FROM writing_style_state WHERE key = ?", [key])
        return rows.first?.first as? String
    }

    private static func setStateValue(_ key: String, _ value: String, in db: Database.Connection) throws {
        try db.execute(
            "INSERT INTO writing_style_state (key, value) VALUES (?, ?) " +
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [key, value]
        )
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
