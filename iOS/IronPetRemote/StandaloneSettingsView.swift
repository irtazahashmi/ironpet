import IronPetKit
import SwiftUI
import UIKit

/// Settings of the phone running on its own: the mode, the Macs it syncs with, the providers and models for chat and summaries, and
/// the app connections.
struct StandaloneSettingsView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    let switchToRemote: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var routing: ModelRouting
    @State private var separateSummary: Bool
    @State private var pairing = false
    /// Moves on every 30 s while Settings is open, so a Mac whose last success gets older than 2 minutes turns unreachable on screen.
    @State private var now = Date()

    init(agent: StandaloneAgentModel, sync: StandaloneSync, switchToRemote: @escaping () -> Void) {
        self.agent = agent
        self.sync = sync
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
                Section("This device") { DeviceNameRow { sync.rename($0) } }
                PairedDevicesSection(rows: sync.rows(thisDevice: PhoneDeviceName().current, now: now),
                                     remove: { id in Task { await sync.remove(deviceID: id) } },
                                     pair: { pairing = true })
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
            .sheet(isPresented: $pairing) {
                PairDeviceSheet(nodeID: { [database = agent.database] in database.nodeID }, paired: { try sync.add($0) })
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    now = Date()
                }
            }
        }
        .accessibilityIdentifier("standalone-settings")
    }

    private func save() {
        var next = routing
        if !separateSummary { next.summary = nil } else if next.summary == nil { next.summary = next.chat }
        agent.setRouting(next)
    }
}
