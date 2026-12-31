import IronPetKit
import SwiftUI
import UIKit

/// The settings the paired phone keeps itself: its name, its server, Watch pairing and the meeting recordings. The
/// Settings of the paired Mac (`PhoneSettingsView`) shows these sections below the Mac's own.
struct PhoneSettingsSections: View {
    let app: AppModel
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    @State private var keepRecordings: KeepRecordings

    init(app: AppModel, agent: StandaloneAgentModel, sync: StandaloneSync) {
        self.app = app
        self.agent = agent
        self.sync = sync
        _keepRecordings = State(initialValue: agent.database.keepRecordings)
    }

    var body: some View {
        Group {
            Section("This device") { DeviceNameRow { sync.rename($0) } }
            if let server = app.server {
                ServerSection(name: server.displayName, address: server.endpoint.baseURL.absoluteString, status: sync.serverStatus,
                              pairSheet: { [sync] in AnyView(PairDeviceSheet(paired: { try sync.add($0) })) })
            }
            if let device = app.device { WatchPairingSection(device: device) }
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
    }
}
