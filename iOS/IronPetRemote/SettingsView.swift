import IronPetKit
import SwiftUI
import UIKit

struct SettingsView: View {
    let app: AppModel
    let client: IronPetClient
    @State private var device: RemoteDevice?
    @State private var confirming = false
    /// Whether the Mac in use answered: true once it did, false when it did not, nil while asking.
    @State private var reachable: Bool?
    @State private var pairing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if app.phase == .demo {
                    DemoExitSection { dismiss(); app.exitDemo() }.listRowBackground(SharedTheme.card)
                } else {
                    pairedSections
                }
            }
            .navigationTitle("Device")
            .themedScreen()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("device-done") } }
            .confirmationDialog("Unpair from this Mac?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { Task { await app.unpair() } }
            }
            .task {
                guard app.phase != .demo else { return }
                do {
                    device = try await client.device()
                    reachable = true
                } catch ClientError.unauthorized { app.handleUnauthorized() } catch { reachable = false }
            }
            .sheet(isPresented: $pairing) {
                // Read without opening the standalone database for writing, so remote mode stores nothing.
                PairDeviceSheet(nodeID: { StandaloneDatabase.existingNodeID(in: StandaloneAgentModel.defaultDirectory) },
                                paired: { app.completePairing($0) })
            }
        }
    }

    private var pairedSections: some View {
        Group {
            Section("This device") {
                LabeledContent("Name", value: device?.name ?? "…")
                if let seen = device?.lastSeen { LabeledContent("Last seen", value: seen.formatted(date: .abbreviated, time: .shortened)) }
            }
            Section("Mac") {
                LabeledContent("Address", value: client.endpoint.baseURL.absoluteString)
                LabeledContent("Certificate", value: client.endpoint.pin == nil ? "Standard validation" : "Pinned")
            }
            // Remote mode uses one Mac at a time (decision 7 of sync step 3): tapping another one switches to it.
            PairedDevicesSection(rows: DeviceRow.remoteRows(thisDevice: device?.name ?? PhoneDeviceName().current, pairings: app.pairings, currentReachable: reachable),
                                 select: { id in dismiss(); app.use(deviceID: id) },
                                 remove: { id in app.forget(deviceID: id) },
                                 pair: { pairing = true })
            Section {
                Button("Unpair this device", role: .destructive) { confirming = true }.accessibilityIdentifier("unpair-button")
            } footer: {
                Text("The Mac forgets this device and the token is deleted from the Keychain.")
            }
        }.listRowBackground(SharedTheme.card)
    }
}
