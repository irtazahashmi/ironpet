import AppKit
import IronPetCore
import SwiftUI

/// What Settings → Writing style shows and does: the writing rules with a search and a filter by app or website, and adding, editing,
/// switching off and deleting a rule. Calls `WritingStyleAPI` only.
@MainActor
final class WritingStyleSettingsModel: ObservableObject {
    private let api: WritingStyleAPI
    private var token: ChangeToken?
    @Published private(set) var rules: [WritingRule] = []
    /// The apps and websites with rules or with sent messages, for Add rule. The filter uses `filterChoices`.
    @Published private(set) var choices: [WritingScopeOption] = []
    @Published var query = ""
    /// Nil shows every rule.
    @Published var filter: WritingRuleScope?
    @Published private(set) var message: String?
    /// The latest reply hotkey runs, newest first. Empty with screen capture off.
    @Published private(set) var runs: [StoredReplyRun] = []

    init(api: WritingStyleAPI) {
        self.api = api
        reload()
        token = api.changes.observe { [weak self] in self?.reload() }
    }

    /// The apps and websites the filter lists: those with a rule, enabled or not, and the filtered one until the user picks another.
    var filterChoices: [WritingScopeOption] {
        let ruled = Set(rules.map(\.scope))
        return choices.filter { ruled.contains($0.scope) || $0.scope == filter }
    }

    /// The rules the search and filter leave, in the order the list shows them.
    var listed: [WritingRule] { WritingStyle.listed(rules, scope: filter, query: query, names: names) }

    /// The app names from `choices`, for rules that carry none.
    private var names: [WritingRuleScope: String] { Dictionary(choices.map { ($0.scope, $0.name) }, uniquingKeysWith: { first, _ in first }) }

    func reload() {
        let previous = choices
        rules = api.list()
        runs = api.recentDrafts()
        choices = api.scopeChoices()
        // The filtered app's last rule may have gone. Keep it in the list, with the name it had, until the user picks another.
        if let filter, filter != .all, !choices.contains(where: { $0.scope == filter }) {
            choices.append(previous.first { $0.scope == filter } ?? WritingScopeOption(scope: filter, name: WritingScopeOption.name(of: filter)))
        }
    }

    func contains(_ rule: WritingRule) -> Bool { rules.contains { $0.id == rule.id } }

    func name(of rule: WritingRule) -> String {
        WritingScopeOption.name(of: rule.scope, appName: rule.scopeName ?? names[rule.scope])
    }

    func setEnabled(_ rule: WritingRule, _ on: Bool) { run { try api.setEnabled(rule.id, on) } }

    /// Saves an edit. Empty text puts the old text back rather than deleting the rule.
    @discardableResult
    func edit(_ rule: WritingRule, text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != rule.text else { return false }
        return run { try api.edit(rule.id, text: cleaned) }
    }

    func delete(_ rule: WritingRule) { run { try api.delete(rule.id) } }

    /// Adds a rule the user wrote. Returns false and sets `message` when the API refuses it.
    @discardableResult
    func add(text: String, scope: WritingRuleScope, name: String?) -> Bool {
        // A bundle id is no name. Stored as one, it would hide the app's real name for good, since a rule's own name wins.
        let appName: String? = if case .app(let id) = scope, let name, name != id { name } else { nil }
        return run { try api.add(AddWritingRuleRequest(text: text, scope: scope, scopeName: appName, source: .user)) }
    }

    func clearMessage() { message = nil }

    @discardableResult
    private func run(_ body: () throws -> some Any) -> Bool {
        do {
            _ = try body()
            message = nil
            return true
        } catch {
            message = error.localizedDescription
            reload()
            return false
        }
    }
}

/// Settings → Writing style.
struct WritingStyleSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let api = model.writingStyle {
            WritingStyleSettingsBody(api: api)
        } else {
            Form { Text("Writing style is not available yet.").foregroundStyle(.secondary) }.formStyle(.grouped)
        }
    }
}

struct WritingStyleSettingsBody: View {
    @StateObject private var state: WritingStyleSettingsModel
    @State private var adding = false
    @State private var inspected: StoredReplyRun?

    init(api: WritingStyleAPI, query: String = "", filter: WritingRuleScope? = nil) {
        // Built inside the autoclosure, so a redraw of Settings does not read the rules again for a model it throws away.
        _state = StateObject(wrappedValue: {
            let model = WritingStyleSettingsModel(api: api)
            model.query = query
            model.filter = filter
            return model
        }())
    }

    var body: some View {
        let listed = state.listed
        Form {
            Section {
                Text("Reply drafts and rewrites follow the rules for the app or website you are in and the rules for all apps. ironpet adds rules from messages you send and from how you change its drafts. A rule you edit stays as you wrote it, and a rule you delete is not learned again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("Search", text: $state.query, prompt: Text("Search rules"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .accessibilityLabel("Search rules")
                    Picker("App or website", selection: $state.filter) {
                        Text("Every app and website").tag(WritingRuleScope?.none)
                        Text("All apps only").tag(WritingRuleScope?.some(.all))
                        if !state.filterChoices.isEmpty { Divider() }
                        ForEach(state.filterChoices) { option in Text(option.name).tag(WritingRuleScope?.some(option.scope)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("An app or website shows its own rules and the rules for all apps, as a draft there follows them.")
                }
            }
            Section {
                if listed.isEmpty {
                    Text(emptyText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(listed) { rule in
                    WritingRuleRow(rule: rule, scopeName: state.name(of: rule), state: state)
                }
                if let message = state.message {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                HStack {
                    Text(listed.count == 1 ? "1 rule" : "\(listed.count) rules")
                    Spacer()
                    Button("Add Rule…") { state.clearMessage(); adding = true }
                }
            }
            RecentDraftsSection(runs: state.runs, inspected: $inspected)
        }
        .formStyle(.grouped)
        .onAppear { state.reload() }
        .sheet(item: $inspected) { run in RecentDraftDetails(run: run) { inspected = nil } }
        // A refusal shown in the sheet would otherwise stay under the list after Cancel.
        .sheet(isPresented: $adding, onDismiss: { state.clearMessage() }) {
            AddWritingRuleSheet(state: state, initialScope: state.filter ?? .all)
        }
    }

    private var emptyText: String {
        if !state.query.trimmingCharacters(in: .whitespaces).isEmpty { return "No rule matches \"\(state.query)\"." }
        if state.rules.isEmpty {
            return "No rules yet. Add one, or turn on screen capture and ironpet learns them from the messages you send."
        }
        return "No rules for this app or website."
    }
}

/// One rule: its text, editable in place, where it applies and where it came from, a switch and a delete button.
private struct WritingRuleRow: View {
    let rule: WritingRule
    let scopeName: String
    @ObservedObject var state: WritingStyleSettingsModel
    @State private var text: String
    @State private var confirmDelete = false
    @FocusState private var focused: Bool

    init(rule: WritingRule, scopeName: String, state: WritingStyleSettingsModel) {
        self.rule = rule
        self.scopeName = scopeName
        self.state = state
        _text = State(initialValue: rule.text)
    }

    private var details: String {
        var parts = [scopeName, WritingStyle.sourceLabel(rule.source)]
        if rule.edited, rule.source != .user { parts.append("edited") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                TextField("Rule", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .lineLimit(1...6)
                    .focused($focused)
                    .foregroundStyle(rule.enabled ? Color.primary : Color.secondary)
                    .onSubmit(save)
                    .onExitCommand { text = rule.text; focused = false }
                    .accessibilityLabel("Rule text")
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("On", isOn: Binding(get: { rule.enabled }, set: { state.setEnabled(rule, $0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("Follow this rule")
                .help(rule.enabled ? "Drafts follow this rule. Turn it off to pause it." : "Paused. Drafts do not follow this rule.")
            Button {
                // Drop an unsaved edit first, so losing focus to the dialog saves nothing and the deleted text is the stored one.
                text = rule.text
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Delete rule")
            .help("Delete this rule. ironpet does not learn it again for \(scopeName).")
            .confirmationDialog("Delete this rule?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { state.delete(rule) }
            } message: {
                Text("ironpet does not learn it again for \(scopeName).")
            }
        }
        .onChange(of: focused) { _, isFocused in if !isFocused { save() } }
        .onChange(of: rule.text) { _, newText in if !focused { text = newText } }
    }

    private func save() {
        guard state.contains(rule) else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.edit(rule, text: text) { text = rule.text }
    }
}

/// Add rule: the text and where it applies, all apps, an app or website from the list, or a website typed in.
private struct AddWritingRuleSheet: View {
    @ObservedObject var state: WritingStyleSettingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var scope: String
    @State private var host = ""

    /// The picker's tag for a website the user types in.
    private static let typed = "typed"

    init(state: WritingStyleSettingsModel, initialScope: WritingRuleScope) {
        self.state = state
        _scope = State(initialValue: initialScope.description)
    }

    private var picked: (scope: WritingRuleScope, name: String?)? {
        if scope == Self.typed {
            return WritingRuleScope.website(host: host).map { ($0, nil) }
        }
        guard let resolved = WritingRuleScope(stored: scope) else { return nil }
        return (resolved, state.choices.first { $0.scope == resolved }?.name)
    }

    /// A typed website needs a dot and no spaces, so "slack" or "hello world" is not taken for a host.
    private var hostLooksValid: Bool {
        let typed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.contains(".") && !typed.contains(where: \.isWhitespace)
    }

    private var canAdd: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && picked != nil && (scope != Self.typed || hostLooksValid)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Rule").font(.headline)
            Form {
                TextField("Rule", text: $text, prompt: Text("Short and casual, no greeting"), axis: .vertical)
                    .lineLimit(2...5)
                Picker("For", selection: $scope) {
                    Text("All apps").tag(WritingRuleScope.all.description)
                    if !state.choices.isEmpty { Divider() }
                    ForEach(state.choices) { option in Text(option.name).tag(option.scope.description) }
                    Divider()
                    Text("Another website…").tag(Self.typed)
                }
                if scope == Self.typed {
                    TextField("Website", text: $host, prompt: Text("mail.example.com"))
                }
            }
            .formStyle(.columns)
            if let message = state.message {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    guard let picked else { return }
                    if state.add(text: text, scope: picked.scope, name: picked.name) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdd)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// One kept run: the app, when it ran, and the draft or how it ended. Opens the details.
struct RecentDraftsSection: View {
    let runs: [StoredReplyRun]
    @Binding var inspected: StoredReplyRun?

    var body: some View {
        Section {
            if runs.isEmpty {
                Text("No drafts kept. With screen capture on, each run of the reply shortcut shows up here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(runs) { run in
                RecentDraftRow(run: run) { inspected = run }
            }
        } header: {
            Text("Recent drafts")
        } footer: {
            Text("The latest \(WritingStyleAPI.recentDraftLimit) runs, with the prompt ironpet sent and the agent's answer. They are stored on this Mac with the screen capture data, and follow its retention and Delete all.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct RecentDraftRow: View {
    let run: StoredReplyRun
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary)
                        .lineLimit(2)
                        .foregroundStyle(run.outcome == .written ? .primary : .secondary)
                    Text("\(run.appName) · \(run.at.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(run.appName), \(summary)")
        .accessibilityHint("Shows the prompt and the answer")
    }

    private var summary: String {
        switch run.outcome {
        case .written: run.draft ?? "Draft written"
        case .noReply: "No reply needed"
        case .error: run.detail.map { "Failed: \($0)" } ?? "Failed"
        }
    }
}

/// The full prompt ironpet sent and the agent's raw answer for one run.
struct RecentDraftDetails: View {
    let run: StoredReplyRun
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(run.appName) · \(run.at.formatted(date: .abbreviated, time: .shortened))")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    block("Prompt", run.prompt)
                    block("Answer", run.answer ?? run.detail ?? "The agent gave no answer.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 520)
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
