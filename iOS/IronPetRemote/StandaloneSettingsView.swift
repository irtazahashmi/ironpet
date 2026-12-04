import IronPetKit
import SwiftUI

/// Settings of the phone running on its own: the mode, the providers and models for chat and summaries, and the app connections.
struct StandaloneSettingsView: View {
    let agent: StandaloneAgentModel
    let switchToRemote: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var routing: ModelRouting
    @State private var separateSummary: Bool

    init(agent: StandaloneAgentModel, switchToRemote: @escaping () -> Void) {
        self.agent = agent
        self.switchToRemote = switchToRemote
        _routing = State(initialValue: agent.routing)
        _separateSummary = State(initialValue: agent.routing.summary != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mode") {
                    LabeledContent("This phone", value: "Runs IronPet on its own")
                    Button("Use a computer instead") { dismiss(); switchToRemote() }.accessibilityIdentifier("settings-switch-to-remote")
                    Text("Your conversations, meetings, memory, inbox and app connections stay on this phone when you switch.").font(.footnote).foregroundStyle(.secondary)
                }
                ProviderFields(title: "Chat", keys: agent.keys, config: $routing.chat, idPrefix: "settings-chat")
                Section {
                    Toggle("Use another model for meeting summaries", isOn: $separateSummary).accessibilityIdentifier("settings-summary-toggle")
                }
                if separateSummary {
                    ProviderFields(title: "Meeting summaries", keys: agent.keys,
                                   config: Binding(get: { routing.summary ?? routing.chat }, set: { routing.summary = $0 }), idPrefix: "settings-summary")
                }
                ComposioSection(model: agent.composio)
                VoiceSettingsRows(agent: agent)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { save(); dismiss() }.accessibilityIdentifier("settings-done") } }
            .onChange(of: routing) { _, _ in save() }
            .onChange(of: separateSummary) { _, _ in save() }
        }
        .accessibilityIdentifier("standalone-settings")
    }

    private func save() {
        var next = routing
        if !separateSummary { next.summary = nil } else if next.summary == nil { next.summary = next.chat }
        agent.setRouting(next)
    }
}
