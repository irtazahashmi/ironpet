import IronPetKit
import SwiftUI
import UIKit

/// The settings of the agent on this phone: the Macs it syncs with, the providers and models for chat and summaries, the app
/// connections and voice. The phone's own tabs and the Settings of a paired Mac both show these sections, so a key, a model and a
/// pairing are in the same place whether or not a computer is paired.
struct PhoneSettingsSections: View {
    let app: AppModel
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    @State private var routing: ModelRouting
    @State private var separateSummary: Bool
    @State private var petID: String
    @State private var petName: String
    @State private var about: [AboutYouQuestion: AboutYouAnswer]
    @State private var keepRecordings: KeepRecordings
    @State private var aboutSaved: Int?
    private let pets = StandalonePet.bundled()
    /// Moves on every 30 s while Settings is open, so a Mac whose last success gets older than 2 minutes turns unreachable on screen.
    @State private var now = Date()

    init(app: AppModel, agent: StandaloneAgentModel, sync: StandaloneSync) {
        self.app = app
        self.agent = agent
        self.sync = sync
        _routing = State(initialValue: agent.routing)
        _separateSummary = State(initialValue: agent.routing.summary != nil)
        _petID = State(initialValue: agent.pet.id)
        _petName = State(initialValue: agent.pet.name)
        _about = State(initialValue: agent.settings.aboutYou)
        _keepRecordings = State(initialValue: agent.database.keepRecordings)
    }

    var body: some View {
        Group {
            Section("This device") { DeviceNameRow { sync.rename($0) } }
            PairedDevicesSection(rows: sync.rows(thisDevice: PhoneDeviceName().current, now: now),
                                 serverName: app.server?.displayName,
                                 remove: { id in Task { await sync.remove(deviceID: id) } },
                                 pair: {},
                                 pairSheet: { [database = agent.database, sync] in
                                     AnyView(PairDeviceSheet(nodeID: { database.nodeID }, paired: { try sync.add($0) }))
                                 })
            if let device = app.device { WatchPairingSection(device: device) }
            // The sample Mac stays for App Review and for someone without a computer. It runs only while no computer is paired.
            if app.phase == .unpaired {
                Section {
                    Button { app.startDemo() } label: { Label("Try the demo", systemImage: "play.circle") }.accessibilityIdentifier("demo-button")
                } footer: {
                    Text("Look around with sample data from a sample Mac. Nothing leaves this phone.")
                }
            }
            Section {
                Toggle("Phone agent", isOn: Bindable(agent).phoneAgentEnabled).accessibilityIdentifier("phone-agent-toggle")
            } footer: {
                Text("An agent that runs on this phone with your own API key. It works when no computer does. Off, the app uses your computers' agents only.")
            }
            if agent.phoneAgentEnabled {
                ProviderFields(title: "Phone agent", keys: agent.keys, config: $routing.chat, idPrefix: "settings-chat")
                Section {
                    Toggle("Use another model for meeting summaries", isOn: $separateSummary).accessibilityIdentifier("settings-summary-toggle")
                }
                if separateSummary {
                    ProviderFields(title: "Meeting summaries", keys: agent.keys,
                                   config: Binding(get: { routing.summary ?? routing.chat }, set: { routing.summary = $0 }), idPrefix: "settings-summary")
                }
                ComposioSection(model: agent.composio)
                ApprovalSection(policy: agent.approvalPolicy)
                VoiceSettingsRows(agent: agent, sync: sync)
                MeetingProcessingSection(agent: agent, sync: sync)
                // The pet and the answers to About you were steps of the setup. They are settings now, changed whenever you like.
                if agent.asksForPet {
                    StandalonePetStep(petID: $petID, petName: $petName, pets: pets)
                } else {
                    // A paired computer has the pet. This phone shows it and asks for none.
                    Section("Pet") {
                        LabeledContent("Name", value: agent.pet.name).accessibilityIdentifier("shared-pet-name")
                    }
                }
                aboutYouSections
            }
            Section {
                Picker("Keep recordings", selection: $keepRecordings) {
                    ForEach(KeepRecordings.allCases) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("settings-keep-recordings")
            } header: {
                Text("Meetings")
            } footer: {
                Text("This phone deletes the audio of a meeting this long after it started. The meeting, its transcript and its summary stay. The choice syncs to your other devices, and each one applies it to its own audio.")
            }
        }
        .onChange(of: keepRecordings) { _, value in
            agent.database.keepRecordings = value
            agent.removeExpiredAudio()
        }
        .onChange(of: petID) { _, _ in savePet() }
        // The name is logged for sync when the user finishes it, not on every keystroke.
        .onSubmit { savePet() }
        .onDisappear { savePet() }
        .onChange(of: routing) { _, _ in save() }
        .onChange(of: separateSummary) { _, _ in save() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                now = Date()
            }
        }
    }

    @ViewBuilder private var aboutYouSections: some View {
        ForEach(AboutYouQuestion.allCases, id: \.self) { question in
            Section(question.prompt) {
                ForEach(question.chips, id: \.self) { chip in
                    let picked = about[question]?.picks.contains(chip) == true
                    Button {
                        var answer = about[question] ?? AboutYouAnswer()
                        if picked { answer.picks.removeAll { $0 == chip } } else if question.multiple { answer.picks.append(chip) } else { answer.picks = [chip] }
                        about[question] = answer
                        aboutSaved = nil
                    } label: {
                        HStack { Text(chip); Spacer(); if picked { Image(systemName: "checkmark") } }
                    }.foregroundStyle(.primary)
                }
            }
        }
        Section {
            Button("Save to memory") {
                agent.settings.aboutYou = about
                aboutSaved = agent.saveAboutYou(about)
            }.accessibilityIdentifier("about-you-save")
        } footer: {
            if let aboutSaved {
                Text(aboutSaved == 1 ? "1 answer saved to memory." : "\(aboutSaved) answers saved to memory.").accessibilityIdentifier("about-you-saved")
            } else {
                Text("Your answers become memory pages the agent reads.")
            }
        }
    }

    private func savePet() {
        guard agent.asksForPet, !petName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, petID != agent.pet.id || petName != agent.pet.name else { return }
        agent.choosePet(id: petID, name: petName)
    }

    private func save() {
        var next = routing
        if !separateSummary { next.summary = nil } else if next.summary == nil { next.summary = next.chat }
        agent.setRouting(next)
    }
}

/// Settings of a phone with no computer paired: the same sections as a paired phone's Settings, without the Mac's own.
struct PhoneOwnSettingsView: View {
    let app: AppModel
    let agent: StandaloneAgentModel
    let sync: StandaloneSync

    var body: some View {
        Form {
            PhoneSettingsSections(app: app, agent: agent, sync: sync).listRowBackground(SharedTheme.card)
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .accessibilityIdentifier("standalone-settings")
    }
}
