import IronPetKit
import SwiftUI
import UIKit

/// The server section of Settings: the server's name, its address, its status and "Pair with another server". The Device sheet and the
/// Settings of the paired phone both show it.
struct ServerSection: View {
    let name: String
    let address: String
    /// "Synced 07:52", "Offline, 3 changes waiting" or "Not synced yet" (`ServerStatus`).
    let status: String
    /// Opens the pairing sheet. The sheet belongs to the one button because a sheet attached to a group of rows is attached to every
    /// row, and SwiftUI then dismisses it again.
    let pairSheet: () -> AnyView
    @State private var showsPairSheet = false
    @State private var confirmsReplace = false

    var body: some View {
        Section {
            LabeledContent("Name", value: name).accessibilityIdentifier("server-name")
            LabeledContent("Address", value: address).accessibilityIdentifier("server-address")
            LabeledContent("Status", value: status)
                .accessibilityLabel("Status, \(status)")
                .accessibilityIdentifier("server-status")
            Button("Pair with another server") { confirmsReplace = true }
                .accessibilityIdentifier("pair-another-server")
                .sheet(isPresented: $showsPairSheet) { pairSheet() }
                .confirmationDialog("Replace \(name)?", isPresented: $confirmsReplace, titleVisibility: .visible) {
                    Button("Pair another server") { showsPairSheet = true }.accessibilityIdentifier("pair-replace-confirm")
                    Button("Cancel", role: .cancel) {}.accessibilityIdentifier("pair-replace-cancel")
                } message: {
                    Text("This iPhone works with one server. Pairing another removes \(name), what this iPhone pulled from it and the changes still waiting for it.")
                }
        } header: {
            Text("Server")
        }
    }
}

/// The pairing steps: the Macs found on the network, the address field, Scan and the pasted link. The first screen and the "Pair with another
/// server" sheet show it.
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

/// "Pair with another server": the pairing steps in a sheet.
struct PairDeviceSheet: View {
    let paired: (PairedDevice) throws -> Void
    @State private var pairing: PairingModel
    @State private var ask: AskPairingModel
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    /// `paired` keeps the new Mac; when it throws the sheet stays open with the reason.
    init(paired: @escaping (PairedDevice) throws -> Void) {
        self.paired = paired
        _pairing = State(initialValue: PairingModel(deviceName: PhoneDeviceName().current, onPaired: { _ in }))
        _ask = State(initialValue: AskPairingModel(deviceName: PhoneDeviceName().current, onPaired: { _ in }))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                PairingForm(pairing: pairing, ask: ask, error: error).padding()
            }
            .navigationTitle("Pair with another server")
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
        _pairing = State(initialValue: PairingModel(deviceName: PhoneDeviceName().current, onPaired: { [weak app] in app?.completePairing($0) }))
        _ask = State(initialValue: AskPairingModel(deviceName: PhoneDeviceName().current, onPaired: { [weak app] in app?.completePairing($0) }))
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
/// The server section in its three states with sample data, for screenshots (`--preview-server`). Nothing is read or paired.
struct ServerSectionPreview: View {
    var body: some View {
        let synced = Calendar.current.date(bySettingHour: 7, minute: 52, second: 0, of: Date()) ?? Date()
        let states = [ServerStatus.line(lastPulled: synced, offline: false, waiting: 0),
                      ServerStatus.line(lastPulled: synced, offline: true, waiting: 3),
                      ServerStatus.line(lastPulled: nil, offline: false, waiting: 0)]
        return NavigationStack {
            Form {
                ForEach(states, id: \.self) { status in
                    ServerSection(name: "MacBook Pro", address: "https://192.168.1.20:7443", status: status, pairSheet: { AnyView(EmptyView()) })
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
        }
    }
}
#endif
