import IronPetKit
import SwiftUI
import UIKit

/// The Paired devices section of mockup 04a: this phone, then the computer it is paired with and any that is leaving, swipe to Remove, and Pair a computer.
/// Settings and the Device sheet both show it.
struct PairedDevicesSection: View {
    let rows: [DeviceRow]
    /// The name of the computer this phone is paired with. When set, "Pair a computer" asks first, because the new computer replaces it.
    var serverName: String?
    let remove: (String) -> Void
    let pair: () -> Void
    /// When set, the button opens this sheet itself. The sheet belongs to the one button because a sheet attached to a group of rows is
    /// attached to every row, and SwiftUI then dismisses it again.
    var pairSheet: (() -> AnyView)?
    @State private var showsPairSheet = false
    @State private var confirmsReplace = false

    var body: some View {
        Section {
            ForEach(rows) { row in
                if row.isThisDevice {
                    label(row)
                } else {
                    label(row)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Remove", role: .destructive) { remove(row.id) }.accessibilityIdentifier("device-remove-\(row.id)")
                    }
                }
            }
            Button("Pair a computer") { if serverName != nil { confirmsReplace = true } else { startPairing() } }
                .accessibilityIdentifier("pair-new-device")
                .sheet(isPresented: $showsPairSheet) { pairSheet?() }
                .confirmationDialog(replaceTitle, isPresented: $confirmsReplace, titleVisibility: .visible) {
                    Button("Pair a new computer") { startPairing() }.accessibilityIdentifier("pair-replace-confirm")
                    Button("Cancel", role: .cancel) {}.accessibilityIdentifier("pair-replace-cancel")
                } message: {
                    Text("This iPhone syncs with one computer. \(serverName ?? "") gets this iPhone's latest changes and is then removed. Everything stays on this iPhone.")
                }
        } header: {
            Text("Paired devices")
        } footer: {
            Text("Swipe a device to remove it.")
        }
    }

    private var replaceTitle: String { "Replace \(serverName ?? "")?" }

    private func startPairing() { if pairSheet != nil { showsPairSheet = true } else { pair() } }

    private func label(_ row: DeviceRow) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label(row.name, systemImage: row.symbol).labelStyle(DeviceLabelStyle())
                if let status = row.status { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer()
            if let trailing = row.trailing { Text(trailing).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("device-row-\(row.id)")
    }
}

/// The icon close to the name, as in the mockup, instead of the list's icon column.
private struct DeviceLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.body); configuration.title }
    }
}

/// The pairing steps: the Macs found on the network, the address field, Scan and the pasted link. The first screen and the "Pair a
/// computer" sheet show it.
struct PairingForm: View {
    let pairing: PairingModel
    let ask: AskPairingModel
    var error: String?
    @State private var scanning = false

    var body: some View {
        VStack(spacing: 28) {
            PairFromPhoneSection(ask: ask)
            if !ask.isBusy { PairingControls(pairing: pairing, scanning: $scanning) }
            if let error {
                Label(error, systemImage: SharedSymbols.warning).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("pair-device-error")
            }
        }
        .sheet(isPresented: $scanning) {
            ScannerSheet { code in
                scanning = false
                pairing.linkText = code
                pairing.submit(code)
            }
        }
    }
}

/// "Pair a computer": the pairing steps in a sheet. A phone only pairs to a Mac (decision 4 of sync step 3), so the link is always a Mac's.
struct PairDeviceSheet: View {
    let paired: (PairedDevice) throws -> Void
    @State private var pairing: PairingModel
    @State private var ask: AskPairingModel
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    /// `nodeID` is this phone's node id, sent so the Mac lists it as a sync peer. `paired` keeps the new Mac; when it throws the sheet
    /// stays open with the reason.
    init(nodeID: @escaping () -> String?, paired: @escaping (PairedDevice) throws -> Void) {
        self.paired = paired
        _pairing = State(initialValue: PairingModel(deviceName: PhoneDeviceName().current, nodeID: nodeID, onPaired: { _ in }))
        _ask = State(initialValue: AskPairingModel(deviceName: PhoneDeviceName().current, nodeID: nodeID, onPaired: { _ in }))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                PairingForm(pairing: pairing, ask: ask, error: error).padding()
            }
            .navigationTitle("Pair a computer")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pairing.cancel(); ask.cancel(); dismiss() }.accessibilityIdentifier("pair-device-cancel")
                }
            }
        }
        .onAppear {
            let keep: (PairedDevice) -> Void = { device in
                do {
                    try paired(device)
                    dismiss()
                } catch let failure {
                    error = failure.localizedDescription
                }
            }
            pairing.onPaired = keep
            ask.onPaired = keep
        }
        .accessibilityIdentifier("pair-device-sheet")
    }
}

/// The first screen of a phone with no server: the pairing steps and "Try the demo" for App Review. Nothing else works without a server,
/// so there is no tab and no Settings behind it.
struct UnpairedView: View {
    let app: AppModel
    @State private var pairing: PairingModel
    @State private var ask: AskPairingModel

    init(app: AppModel) {
        self.app = app
        // The node id of the phone's own data, so the computer lists this phone as a sync peer. Read without opening the database for writing.
        let nodeID: () -> String? = { StandaloneDatabase.existingNodeID(in: StandaloneAgentModel.defaultDirectory) }
        _pairing = State(initialValue: PairingModel(deviceName: PhoneDeviceName().current, nodeID: nodeID, onPaired: { [weak app] in app?.completePairing($0) }))
        _ask = State(initialValue: AskPairingModel(deviceName: PhoneDeviceName().current, nodeID: nodeID, onPaired: { [weak app] in app?.completePairing($0) }))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 12) {
                        Image(systemName: SharedSymbols.pet)
                            .font(.system(size: 56, weight: .medium))
                            .frame(width: 96, height: 96)
                            .chromeGlass(in: Circle())
                            .accessibilityHidden(true)
                        Text("Connect to your IronPet server").font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        Text("Your pet, chats, inbox and memory live on your server. Pair this phone with it to see them.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 12)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("pairing-hero")
                    if let notice = app.notice {
                        Text(notice).font(.subheadline).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                            .chromeGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .accessibilityIdentifier("pairing-notice")
                    }
                    PairingForm(pairing: pairing, ask: ask)
                    VStack(spacing: 8) {
                        Button { app.startDemo() } label: { Label("Try the demo", systemImage: "play.circle") }
                            .accessibilityIdentifier("demo-button")
                        Text("Look around with sample data from a sample Mac. Nothing leaves this phone.")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
            .navigationTitle("IronPet")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
        }
        .accessibilityIdentifier("unpaired")
    }
}

#if DEBUG
/// The standalone Settings' Devices section with sample data, for screenshots (`--preview-devices`). Nothing is read or paired.
struct DevicesPreview: View {
    var body: some View {
        let now = Date()
        let calendar = Calendar.current
        // 09:12 today, as in the mockup, or ten minutes ago before then: a last success in the future would read as reachable.
        let morning = min(calendar.date(bySettingHour: 9, minute: 12, second: 0, of: now) ?? now, now.addingTimeInterval(-600))
        let records = [
            SyncPeerRecord(nodeID: "node_00000000000000aa", name: "MacBook Pro", kind: .mac, direction: .outbound, deviceID: "a", lastSuccess: now),
            SyncPeerRecord(nodeID: "node_00000000000000bb", name: "Studio test", kind: .mac, direction: .outbound, deviceID: "b", lastSuccess: morning,
                           unreachableSince: morning),
        ]
        // "a" is the server, "b" is leaving.
        let pairings = PairedDevices(records.map {
            PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.20:7443")!), token: "", deviceID: $0.deviceID ?? "", nodeID: $0.nodeID, name: $0.name)
        })
        return NavigationStack {
            Form {
                PairedDevicesSection(rows: DeviceRow.rows(thisDevice: "iPhone", pairings: pairings, records: records, now: now), serverName: "MacBook Pro", remove: { _ in }, pair: {})
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
        }
    }
}
#endif
