import IronPetCore
import SwiftUI

/// Settings → Automations: the approval, failure and timing settings that apply to every automation.
/// The automations themselves are in the main window's Automations section.
struct AutomationSettingsPage: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        Form {
            Section {
                Toggle("Auto-approve automation changes", isOn: Binding(
                    get: { store.config.automations.autoApprove },
                    set: { on in
                        store.update { $0.automations.autoApprove = on }
                        if on { model.automations?.reviewApprovals() }
                    }))
                Toggle("Show bubbles", isOn: Binding(
                    get: { store.config.automations.autoApproveBubbles },
                    set: { on in store.update { $0.automations.autoApproveBubbles = on } }))
                    .disabled(!store.config.automations.autoApprove)
            } header: {
                Text("Approval")
            } footer: {
                Text("Scripts a pet writes can run shell commands without review. A command, script or prompt a pet writes waits for your Approve first, unless auto-approve is on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Ask the pet to fix automations that fail", isOn: Binding(
                    get: { store.config.automations.autoFix },
                    set: { on in store.update { $0.automations.autoFix = on } }))
            } header: {
                Text("Failures")
            } footer: {
                Text("When a poll, script, shell command or prompt fails, ironpet sends the error to the current chat and asks your pet to fix it with the automation tools. Changes to a command, script or prompt still wait for your Approve. At most one request per automation every 6 hours, and only after it has run fine since the last one.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Speak up", selection: Binding(get: { store.config.nudges.mode }, set: { mode in store.update { $0.nudges.mode = mode } })) {
                    Text("Quietly, only when it matters").tag(Config.Nudges.Mode.quiet)
                    Text("Proactively").tag(Config.Nudges.Mode.proactive)
                }
                Toggle("Only nudge during work hours", isOn: Binding(
                    get: { store.config.nudges.workHours.enabled },
                    set: { on in store.update { $0.nudges.workHours.enabled = on } }))
                if store.config.nudges.workHours.enabled {
                    DatePicker("From", selection: hours(\.start), displayedComponents: .hourAndMinute)
                    DatePicker("Until", selection: hours(\.end), displayedComponents: .hourAndMinute)
                    LabeledContent("On") {
                        HStack(spacing: 4) {
                            ForEach(Self.days, id: \.key) { day in
                                Toggle(day.label, isOn: Binding(
                                    get: { store.config.nudges.workHours.weekdays.contains(day.key) },
                                    set: { on in
                                        store.update {
                                            var days = $0.nudges.workHours.weekdays.filter { $0 != day.key }
                                            if on { days.append(day.key) }
                                            $0.nudges.workHours.weekdays = Config.Nudges.WorkHours.dayNames.filter(days.contains)
                                        }
                                    }))
                                    .toggleStyle(.button)
                            }
                        }
                    }
                }
            } header: {
                Text("Nudges")
            } footer: {
                Text("Quiet holds back the welcome-back summary and new task suggestions. Outside work hours, reminders and those bubbles also wait. Approvals, failures and automations you scheduled still come through.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Timing") {
                LabeledContent("Reset after being away") { minutes(\.idleResetMinutes, range: 1...60) }
                LabeledContent("Snooze for") { minutes(\.snoozeMinutes, range: 1...120) }
                LabeledContent("Keep logs for") {
                    let days = store.config.automations.logRetentionDays
                    Stepper(value: Binding(get: { days }, set: { value in store.update { $0.automations.logRetentionDays = value } }),
                            in: 1...365, step: 1) {
                        Text("\(days) day\(days == 1 ? "" : "s")").monospacedDigit().frame(minWidth: 56, alignment: .trailing)
                    }
                    .fixedSize()
                }
            }
        }
        .formStyle(.grouped)
    }

    private static let days: [(key: String, label: String)] = [("mon", "Mon"), ("tue", "Tue"), ("wed", "Wed"), ("thu", "Thu"), ("fri", "Fri"), ("sat", "Sat"), ("sun", "Sun")]

    /// A work-hours time of day as a Date, for the picker. Only the hour and minute are read back.
    private func hours(_ path: WritableKeyPath<Config.Nudges.WorkHours, String>) -> Binding<Date> {
        Binding(
            get: {
                let minutes = Config.Nudges.WorkHours.minutes(store.config.nudges.workHours[keyPath: path]) ?? 0
                return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                let text = Config.Nudges.WorkHours.text(minutes: (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
                store.update { $0.nudges.workHours[keyPath: path] = text }
            })
    }

    private func minutes(_ path: WritableKeyPath<Config.Reminders, Double>, range: ClosedRange<Double>) -> some View {
        let value = Binding(get: { store.config.reminders[keyPath: path] }, set: { v in store.update { $0.reminders[keyPath: path] = v } })
        return Stepper(value: value, in: range, step: 5) {
            Text("\(Int(value.wrappedValue)) min").monospacedDigit().frame(minWidth: 56, alignment: .trailing)
        }
        .fixedSize()
    }
}
