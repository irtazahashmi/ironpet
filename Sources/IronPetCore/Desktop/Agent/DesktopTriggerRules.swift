import Foundation

/// The rules the user made by voice. A session rule lives in memory until desktop mode turns off. An always rule is kept in a file
/// (`~/.ironpet/desktop-triggers.json`, mode 0600) with the phrase, the control's name and the app, and nothing that was heard.
@MainActor
package final class DesktopTriggerRules {
    package static let limit = 20

    package enum Saved: Equatable {
        case saved(DesktopTriggerRule, replaced: Bool)
        case full
    }

    package private(set) var rules: [DesktopTriggerRule] = []
    private let file: URL?
    /// The file could not be read. It is copied aside before the first write, so a damaged file is never lost.
    private var damaged = false
    /// Called after every change, for the Settings list.
    package var onChange: () -> Void = {}

    /// `file` is where always rules live. Nil keeps everything in memory. A missing or damaged file loads as no rules and is not touched.
    package init(file: URL?) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode([DesktopTriggerRule].self, from: data) {
            rules = loaded.filter { $0.lasts == .always }
        } else {
            damaged = true
        }
    }

    package var hasEnabled: Bool { rules.contains { $0.enabled } }

    /// Whether `save` would take this rule: one that replaces another always fits.
    package func canSave(_ rule: DesktopTriggerRule) -> Bool {
        rules.count < Self.limit || rules.contains { $0.trigger == rule.trigger && $0.app == rule.app }
    }

    /// A rule with the same trigger and app is replaced. A new rule past the limit is refused.
    @discardableResult
    package func save(_ rule: DesktopTriggerRule) -> Saved {
        let same = rules.firstIndex { $0.trigger == rule.trigger && $0.app == rule.app }
        if same == nil, rules.count >= Self.limit { return .full }
        let replacedAlways = same.map { rules[$0].lasts == .always } ?? false
        if let same { rules.remove(at: same) }
        rules.append(rule)
        changed(persist: rule.lasts == .always || replacedAlways)
        return .saved(rule, replaced: same != nil)
    }

    /// Removes the rules whose trigger `words` names: the phrase, or a sound's name ("snap", "the clap"). Returns what it removed.
    package func forget(matching words: String) -> [DesktopTriggerRule] {
        var query = DesktopFastPath.normalize(words)
        for lead in ["the ", "my ", "that "] where query.hasPrefix(lead) { query.removeFirst(lead.count) }
        if query.hasSuffix(" rule") { query.removeLast(5) }
        guard !query.isEmpty else { return [] }
        let hits = rules.filter { rule in
            if case .phrase(let text) = rule.trigger { return text == query }
            return rule.trigger.soundName == query
        }
        remove(ids: Set(hits.map(\.id)))
        return hits
    }

    package func setEnabled(id: UUID, _ on: Bool) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules[index].enabled != on else { return }
        rules[index].enabled = on
        changed(persist: rules[index].lasts == .always)
    }

    package func remove(id: UUID) { remove(ids: [id]) }

    private func remove(ids: Set<UUID>) {
        let removed = rules.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        rules.removeAll { ids.contains($0.id) }
        changed(persist: removed.contains { $0.lasts == .always })
    }

    /// Desktop mode turned off: the session rules go.
    package func clearSession() {
        guard rules.contains(where: { $0.lasts == .session }) else { return }
        rules.removeAll { $0.lasts == .session }
        changed(persist: false)
    }

    /// The enabled rule for this event in this app. A rule for the app wins over one for every app.
    package func match(_ event: DesktopTriggerEvent, app: String?) -> DesktopTriggerRule? {
        let hits = rules.filter { $0.enabled && $0.trigger == event.trigger && ($0.app == nil || $0.app == app) }
        return hits.first { $0.app != nil } ?? hits.first
    }

    /// Whether any enabled rule, in any app, has this trigger. A cheap check before the front app is read.
    package func hasEnabledRule(for trigger: DesktopTrigger) -> Bool { rules.contains { $0.enabled && $0.trigger == trigger } }

    /// Whether any enabled rule starts with a snap, a double snap or a clap. The microphone is listened to for sounds only then.
    package var hasEnabledSound: Bool {
        rules.contains { rule in
            guard rule.enabled else { return false }
            if case .phrase = rule.trigger { return false }
            return true
        }
    }

    package func summary() -> String {
        rules.isEmpty ? "There are no rules." : rules.map { DesktopTriggerText.settingsLine($0) }.joined(separator: "\n")
    }

    private func changed(persist: Bool) {
        if persist { write() }
        onChange()
    }

    private func write() {
        guard let file else { return }
        let always = rules.filter { $0.lasts == .always }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(always) else { return }
        let fm = FileManager.default
        if damaged {
            try? fm.copyItem(at: file, to: file.appendingPathExtension("broken"))
            damaged = false
        }
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tmp")
        try? fm.removeItem(at: temporary)
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        // rename(2) replaces the old file in one step on macOS and Linux. `replaceItemAt` does not do that on Linux, and Windows
        // refuses to rename over a file, so there the old file goes first.
        if rename(temporary.path, file.path) != 0 {
            try? fm.removeItem(at: file)
            if rename(temporary.path, file.path) != 0 { try? fm.removeItem(at: temporary) }
        }
    }
}
