import Foundation

package struct AddWritingRuleRequest: Codable, Equatable {
    package init(text: String, scope: WritingRuleScope, scopeName: String? = nil, source: WritingRuleSource = .user) {
        self.text = text
        self.scope = scope
        self.scopeName = scopeName
        self.source = source
    }

    package var text: String
    package var scope: WritingRuleScope
    /// The app's name, shown with an app scope.
    package var scopeName: String?
    package var source: WritingRuleSource = .user
}

/// The writing rules reply drafts and rewrites follow, per app or website or for all apps (`~/.ironpet/writing-style.json`).
/// Settings → Writing style reads and changes them only here. Learning may also write through the store; either way `changes` fires.
@MainActor
package final class WritingStyleAPI {
    /// Fires after a write to the rules saved, whether it came through this API or straight through the store, as from learning.
    package let changes = ChangeSignal()
    private let store: WritingStyleStore

    package init(store: WritingStyleStore) {
        self.store = store
        // The store notifies on the thread that wrote. A write on the main thread (this API's own calls) sends at once, so a caller
        // sees `changes` before its call returns; a background write (learning) hops to the main actor.
        store.observe { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.changes.send() }
            } else {
                Task { @MainActor [weak self] in self?.changes.send() }
            }
        }
    }

    /// The apps and websites the user sent messages in. Screen capture sets it once it exists; empty until then.
    package var sentScopes: () -> [WritingScopeOption] = { [] }

    /// The latest reply hotkey runs, newest first. Screen capture sets it once it exists; empty until then.
    package var replyRuns: () -> [StoredReplyRun] = { [] }

    /// How many runs are kept.
    package nonisolated static var recentDraftLimit: Int { CaptureStore.maxReplyRuns }

    /// The latest reply hotkey runs with their prompt and the agent's answer, newest first.
    package func recentDrafts() -> [StoredReplyRun] { replyRuns() }

    /// Every rule, in the order they were added.
    package func list() -> [WritingRule] { store.rules() }

    /// The apps and websites to filter by or to add a rule for: those with rules and those the user sent messages in, by name.
    /// All apps is not in the list.
    package func scopeChoices() -> [WritingScopeOption] { WritingScopeOption.merged(rules: store.rules(), others: sentScopes()) }

    package func get(_ id: String) throws -> WritingRule {
        guard let rule = store.rule(id) else { throw APIError.notFound("no writing rule with id \"\(id)\"") }
        return rule
    }

    /// The enabled rules a draft in `scope` follows: that scope's rules first, then the all-apps rules.
    package func enabledRules(for scope: WritingRuleScope) -> [WritingRule] { store.enabledRules(for: scope) }

    /// The scope of a reply draft: the page's host for a browser page, otherwise the app's bundle id.
    package nonisolated func scope(bundleId: String, url: String?) -> WritingRuleScope { .resolve(bundleId: bundleId, url: url) }

    /// Whether `text` matches a rule the user deleted in `scope`. Learning drops such a text.
    package func isDeleted(_ text: String, scope: WritingRuleScope) -> Bool { store.isDeleted(text, scope: scope) }

    /// Adds a rule. Empty text is `invalid`. Text that is already a rule in the scope, or that learning offers after the user deleted
    /// it there, is `conflict`.
    @discardableResult
    package func add(_ request: AddWritingRuleRequest) throws -> WritingRule {
        try run { try store.add(request.text, scope: request.scope, scopeName: request.scopeName, source: request.source) }
    }

    /// Changes the text and marks the rule edited, so learning keeps it as written.
    @discardableResult
    package func edit(_ id: String, text: String) throws -> WritingRule {
        try run { try store.edit(id, text: text) }
    }

    /// Turns a rule on or off. An off rule stays in the list and out of prompts.
    @discardableResult
    package func setEnabled(_ id: String, _ enabled: Bool) throws -> WritingRule {
        try run { try store.setEnabled(id, enabled) }
    }

    /// Deletes a rule. Its text is remembered for its scope, so learning does not add it again.
    package func delete(_ id: String) throws {
        try run { try store.delete(id) }
    }

    /// Runs a store write. The store announces a saved change through `observe`, so a refused write fires nothing.
    private func run<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as WritingStyleError {
            switch error {
            case .empty: throw APIError.invalid("a writing rule cannot be empty")
            case .notFound(let id): throw APIError.notFound("no writing rule with id \"\(id)\"")
            case .duplicate: throw APIError.conflict("that rule already exists for this app or website")
            case .deleted: throw APIError.conflict("that rule was deleted for this app or website")
            }
        } catch {
            throw APIError.failed("could not save the writing rules: \(error.localizedDescription)")
        }
    }
}
