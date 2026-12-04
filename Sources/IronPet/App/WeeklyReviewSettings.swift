import IronPetCore
import SwiftUI

/// The text of the weekly review's settings, kept apart from the view so tests can check it.
enum WeeklyReviewText {
    /// Why the review does not run, or nil when it can.
    static func blocker(review: Config.Review, captureEnabled: Bool) -> String? {
        guard review.enabled else { return nil }
        return captureEnabled ? nil : "The review needs screen capture. Without it ironpet has no record of where your time went, so the review does not run. Turn on screen capture above."
    }

    /// "Runs on Friday at 16:00", "Off", or "Waiting for screen capture".
    static func status(review: Config.Review, captureEnabled: Bool) -> String {
        if !review.enabled { return "Off" }
        if !captureEnabled { return "Waiting for screen capture" }
        return "Runs on \(TimeFormat.schedule(review))"
    }

    /// Whether a rule can be added: both fields filled, the pattern not there yet (ignoring case) and the list under its limit.
    static func canAdd(pattern: String, project: String, to rules: [Config.Review.ProjectRule]) -> Bool {
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, !project.isEmpty, rules.count < Config.Review.maxRules else { return false }
        return !rules.contains { $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame }
    }
}

/// Settings → Screen → Weekly review: when the review runs and which pages count as which project.
struct WeeklyReviewSections: View {
    @ObservedObject private var store = SettingsAPI.live
    @State private var pattern = ""
    @State private var project = ""

    private var review: Config.Review { store.config.review }
    private var captureEnabled: Bool { store.config.screenCapture.enabled }

    private func update(_ change: @escaping (inout Config.Review) -> Void) { store.update { change(&$0.review) } }

    var body: some View {
        Group {
            Section {
                Toggle("Weekly review", isOn: Binding(get: { review.enabled }, set: { on in update { $0.enabled = on } }))
                if review.enabled {
                    Picker("Day", selection: Binding(get: { review.weekday }, set: { day in update { $0.weekday = day } })) {
                        ForEach(1...7, id: \.self) { Text(Calendar.current.weekdaySymbols[$0 - 1]).tag($0) }
                    }
                    DatePicker("Time", selection: timeBinding, displayedComponents: .hourAndMinute)
                    LabeledContent("Status") { Text(WeeklyReviewText.status(review: review, captureEnabled: captureEnabled)).foregroundStyle(.secondary) }
                }
                if let blocker = WeeklyReviewText.blocker(review: review, captureEnabled: captureEnabled) {
                    Label(blocker, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                        .accessibilityLabel("Weekly review blocked. \(blocker)")
                }
            } header: {
                Text("Weekly review")
            } footer: {
                Text("Once a week your agent reads the time ledger and what screen capture saw, finds the routines that cost the most time, and posts one report to the chat with a way to make each one faster. The agent can only read: it cannot change files, tasks or automations, or send anything. The report stays on this Mac and is kept under Time in the main window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if review.projectRules.isEmpty {
                    Text("No rules. Time is grouped by app.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(review.projectRules) { rule in
                    HStack {
                        Text(rule.pattern).lineLimit(1)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary).accessibilityLabel("counts as")
                        Text(rule.project).lineLimit(1)
                        Spacer()
                        Button { update { $0.projectRules.removeAll { $0.id == rule.id } } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove this rule").accessibilityLabel("Remove rule \(rule.pattern)")
                    }
                }
                HStack {
                    TextField("Page address or app", text: $pattern, prompt: Text("github.com/acme/*")).labelsHidden().onSubmit(add)
                        .accessibilityLabel("Page address or app")
                    TextField("Project", text: $project, prompt: Text("Project")).labelsHidden().onSubmit(add)
                        .accessibilityLabel("Project")
                    Button("Add", action: add).disabled(!WeeklyReviewText.canAdd(pattern: pattern, project: project, to: review.projectRules))
                }
            } header: {
                Text("Project rules")
            } footer: {
                Text("The first matching rule files the time under that project. An address pattern such as github.com/acme/* counts every page under it as the project. An app name or bundle id counts everything in that app. Agents read the result with time_report and group_by project.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func add() {
        guard WeeklyReviewText.canAdd(pattern: pattern, project: project, to: review.projectRules) else { return }
        let rule = Config.Review.ProjectRule(pattern: pattern, project: project)
        update { $0.projectRules.append(rule) }
        pattern = ""
        project = ""
    }

    /// The picker works on a date, so the hour and minute ride on today's date.
    private var timeBinding: Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: review.hour, minute: review.minute, second: 0, of: Date()) ?? Date() },
                set: { date in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                    update { $0.hour = parts.hour ?? 16; $0.minute = parts.minute ?? 0 }
                })
    }
}
