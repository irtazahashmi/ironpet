import IronPetKit
import SwiftUI
import UIKit

/// The settings the paired phone keeps itself: its name, the Macs it syncs with, Watch pairing, the meeting recordings and voice. The
/// Settings of the paired Mac (`PhoneSettingsView`) shows these sections below the Mac's own.
struct PhoneSettingsSections: View {
    let app: AppModel
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    @State private var keepRecordings: KeepRecordings
    /// Moves on every 30 s while Settings is open, so a Mac whose last success gets older than 2 minutes turns unreachable on screen.
    @State private var now = Date()

    init(app: AppModel, agent: StandaloneAgentModel, sync: StandaloneSync) {
        self.app = app
        self.agent = agent
        self.sync = sync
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
            VoiceSettingsRows(agent: agent, sync: sync)
            MeetingProcessingSection(agent: agent, sync: sync)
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
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                now = Date()
            }
        }
    }
}
