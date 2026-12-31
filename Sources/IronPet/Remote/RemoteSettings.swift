import AppKit
import enum IronPetKit.SharedSymbols
import CoreImage.CIFilterBuiltins
import IronPetCore
import struct IronPetKit.SyncSummary
import SwiftUI

/// Settings → Devices: the switch for the remote API, the pairing code and the paired devices.
struct RemoteSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let remote = model.remote {
            RemoteSettingsBody(remote: remote).formStyle(.grouped)
        } else {
            Form { Text("The remote API is not available.").foregroundStyle(.secondary) }.formStyle(.grouped)
        }
    }
}

private struct RemoteSettingsBody: View {
    private static let customTag = "__custom__"

    @ObservedObject var remote: RemoteController
    @ObservedObject private var store = SettingsAPI.live
    @State private var machineName = ""
    @State private var customText = ""
    @State private var customMode = false
    @State private var confirmRotate = false
    @State private var copied = false
    @State private var pairingMac = false
    @State private var pairingCode = false

    private var config: Config.Remote { store.config.remote }

    var body: some View {
        Form {
            switchSection
            if config.enabled { pairSection }
            devicesSection
            if remote.jobHostChoices.count > 1 { jobHostSection }
        }
        .onAppear {
            machineName = config.machineName
            let known = remote.addresses.contains { $0.value == config.address }
            customMode = !config.address.isEmpty && !known
            customText = customMode ? config.address : ""
            remote.refreshDevices()
            remote.refreshAddresses()
            remote.pageAppeared()
        }
        // The code is only good while this page shows it.
        .onDisappear { remote.pageDisappeared(); remote.markSummariesSeen(); copied = false }
        .onChange(of: remote.pairing) { _ in remote.ensurePairing() }
    }

    private var switchSection: some View {
        Section {
            Toggle("Remote API", isOn: Binding(get: { config.enabled }, set: { on in store.update { $0.remote.enabled = on } }))
            LabeledContent("Status") { statusLabel }
        } footer: {
            Text("Off by default. When on, ironpet listens on the network address you pick below over HTTPS, and on 127.0.0.1. A paired device with its own token can read and change your Inbox, and anything else that reaches the port is refused without one. On a public Wi-Fi, others on that network can reach the pairing endpoint, so keep it off there. Turning it off closes the port and every open connection, and paired devices stay paired.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var statusLabel: some View {
        switch remote.status {
        case .off: Text("Off").foregroundStyle(.secondary)
        case .listening(let port):
            let line = RemoteController.listeningLine(endpoint: remote.endpoint, port: port)
            if line.waiting {
                Label(line.text, systemImage: SharedSymbols.warning).foregroundStyle(.orange).font(.caption)
            } else {
                Label(line.text, systemImage: SharedSymbols.done).foregroundStyle(.green)
            }
        case .failed(let message): Label(message, systemImage: SharedSymbols.warning).foregroundStyle(.orange).font(.caption)
        }
    }

    private var selection: Binding<String> {
        Binding(get: {
            if customMode { return Self.customTag }
            if config.address.isEmpty { return remote.addresses.first?.value ?? "" }
            return remote.addresses.contains { $0.value == config.address } ? config.address : Self.customTag
        }, set: { value in
            if value == Self.customTag {
                customMode = true
            } else {
                customMode = false
                store.update { $0.remote.address = value }
            }
        })
    }

    private var pairSection: some View {
        Section("Pair this Mac") {
            TextField("Name", text: $machineName, prompt: Text(RemoteController.machineName("")))
                .onChange(of: machineName) { _ in store.update { $0.remote.machineName = machineName } }
            HStack {
                Picker("Network", selection: selection) {
                    ForEach(remote.addresses) { Text($0.label).tag($0.value) }
                    Text("Add custom address…").tag(Self.customTag)
                }
                Button { remote.refreshAddresses() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Read the network addresses again")
            }
            if selection.wrappedValue == Self.customTag { customHelp }
            if let link = remote.pairingLink, let code = remote.pairing {
                qrBlock(link: link, code: code)
            } else if remote.endpoint == .none, case .listening = remote.status {
                Text("No network address found. Connect to Wi-Fi or Tailscale and press refresh, or add a custom address.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let note = remote.pairingNote {
                Text(note).font(.caption).foregroundStyle(.orange)
                Button("Regenerate code") { copied = false; remote.startPairing() }
            }
            Text("Phone must be on this Wi-Fi or connected through Tailscale.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func qrBlock(link: String, code: RemotePairingCode) -> some View {
        HStack(alignment: .top, spacing: 14) {
            if let image = Self.qr(link) { Image(nsImage: image).interpolation(.none).resizable().frame(width: 150, height: 150) }
            VStack(alignment: .leading, spacing: 8) {
                Text("Scan this with the ironpet app on your phone. The code works once and expires in five minutes.").font(.caption)
                Button("Regenerate code") { copied = false; remote.startPairing() }
                Button(copied ? "Copied" : "Copy pairing link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    copied = true
                }
            }
        }
    }

    private var customHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Custom address", text: $customText, prompt: Text("https://mac.tailnet.ts.net"))
                .onSubmit { store.update { $0.remote.address = customText } }
            // Saving on every keystroke would restart the listener on each partial address.
            Button("Use this address") { store.update { $0.remote.address = customText } }
                .disabled(customText.trimmingCharacters(in: .whitespaces) == config.address)
            Text("An IPv4 address of this Mac makes ironpet listen there over HTTPS. A URL or host name is your own HTTPS front, such as Tailscale Serve or a tunnel. It forwards to 127.0.0.1:\(String(config.port)) and has its own certificate, so the code carries no certificate pin.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Point a front at port \(String(config.port)), never 47321, the hook server.").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(RemoteController.serveCommand(port: config.port)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
    }

    private var devicesSection: some View {
        Section("Devices paired with \(remote.machineName)") {
            if remote.keychainAccessNeeded {
                Label("Keychain access needed. Use Allow Keychain access at the top of Settings. Until then this Mac does not sync with the Macs it paired to, and cannot chat in the sessions of a Mac that paired to it.", systemImage: "key.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if remote.rows.isEmpty { Text("No devices are paired.").foregroundStyle(.secondary) }
            ForEach(remote.rows) { row in
                switch row.link {
                case .inbound(let device): inboundRow(device, state: row.state, summary: row.summary, name: row.name, control: remote.controlDeviceID(for: row),
                                                      fullControl: remote.fullControlDeviceID(for: row))
                case .outbound(let peer): outboundRow(peer, state: row.state, summary: row.summary, control: remote.controlDeviceID(for: row))
                }
            }
            if remote.devices.contains(where: { $0.has(RemoteScope.screen) }) {
                Text("A device with Screen text on can read what screen capture stored, with secrets redacted as pets see it, and can pause capture. It makes at most 200 requests an hour.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if remote.devices.contains(where: { $0.has(RemoteScope.control) }) {
                Text("A device with Run commands and change files on can do anything your user account can on this Mac: run any command, and read, change or delete any file, with no approval. A phone is easier to lose than a Mac, so revoke one you lose. Each call is logged on this Mac.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("control-caption")
            }
            if remote.canPairWithMac {
                LabeledContent {
                    Button("Pair…") { pairingMac = true }
                } label: {
                    Text("Pair with another Mac")
                    Text("Paste the pairing link from the other Mac's Devices page. The two Macs then keep each other up to date.")
                }
                .sheet(isPresented: $pairingMac) { PairMacSheet(remote: remote) }
            }
            LabeledContent {
                Button("Pair with a code…") { pairingCode = true }
                    .accessibilityIdentifier("pair-with-code-button")
            } label: {
                Text("Pair with a code")
                Text("For a phone that cannot find this Mac on the network, for example over Tailscale. The phone shows a code. Type it here.")
            }
            .sheet(isPresented: $pairingCode) { PairCodeSheet(remote: remote) }
            if !remote.devices.isEmpty {
                Button("Revoke all and rotate", role: .destructive) { confirmRotate = true }
                    .confirmationDialog("Revoke every device and make a new certificate?", isPresented: $confirmRotate) {
                        Button("Revoke all", role: .destructive) { remote.revokeAllAndRotate() }
                    } message: { Text("Every device must pair again, and QR codes made earlier stop working.") }
            }
        }
    }

    /// Which Mac runs the background jobs. Hidden while this Mac is the only Mac it knows, since there is nothing to choose.
    private var jobHostSection: some View {
        Section {
            Picker("Job host", selection: Binding(get: { remote.jobHostChoices.first { $0.isHost }?.node ?? "" },
                                                  set: { remote.setJobHost($0) })) {
                ForEach(remote.jobHostChoices) { choice in
                    Text(choice.isThisMac ? "\(choice.name) (this Mac)" : choice.name).tag(choice.node)
                }
            }
            .accessibilityIdentifier("job-host-picker")
            if let note = remote.jobHostStaleNote {
                Text(note).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("job-host-stale")
            }
        } header: {
            Text("Background jobs")
        } footer: {
            Text("Only the job host runs the inbox scan, the inbox review, the memory digest, the journal and writing style learning, so two Macs do not repeat them. The choice reaches the other Macs with their next sync. Until you choose, the Mac with the lowest node id runs them.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func inboundRow(_ device: RemoteDevice, state: SyncPeerState, summary: SyncSummary?, name: String, control: String?, fullControl: String?) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(device.name)
                Text(Self.detail(device)).font(.caption).foregroundStyle(.secondary)
                statusLine(state, id: device.id)
                summaryLines(summary, peer: name)
                if device.kind != .windows, device.has(RemoteScope.screen) {
                    let reads = remote.screenReadsToday(device.id)
                    Text("Screen read \(reads) time\(reads == 1 ? "" : "s") today").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("screen-reads-\(device.id)")
                }
                controlSwitch(control, row: device.id)
                fullControlSwitch(fullControl)
            }
            Spacer()
            // A desktop app's Full control includes screen text, so it has no switch of its own.
            if device.kind != .windows {
                Toggle("Screen text", isOn: Binding(get: { device.has(RemoteScope.screen) }, set: { remote.setScreenAccess(device.id, granted: $0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .help("Lets this device read redacted screen capture text and pause capture. Off until you turn it on here.")
            }
            Button("Revoke", role: .destructive) { remote.revoke(device.id) }
        }
    }

    /// "Run commands and change files on this Mac" for one Mac. `id` is the device row it writes; nil when the row has no token of this Mac. `row` names the switch for tests.
    @ViewBuilder private func controlSwitch(_ id: String?, row: String) -> some View {
        if let id {
            Toggle("Run commands and change files on this Mac",
                   isOn: Binding(get: { remote.devices.first { $0.id == id }?.has(RemoteScope.control) ?? false }, set: { remote.setControlAccess(id, granted: $0) }))
                .toggleStyle(.switch).controlSize(.small)
                .help("Lets this device's agent run any command and read, change or delete any file your user account can, without asking. Off until you turn it on here.")
                .accessibilityIdentifier("control-switch-\(row)")
        }
    }

    /// "Full control" for one desktop app on another computer. `id` is the device row it writes; nil for a phone, a watch and a Mac.
    @ViewBuilder private func fullControlSwitch(_ id: String?) -> some View {
        if let id {
            Toggle("Full control",
                   isOn: Binding(get: { remote.devices.first { $0.id == id }?.has(RemoteScope.desktop) ?? false }, set: { remote.setFullControlAccess(id, granted: $0) }))
                .toggleStyle(.switch).controlSize(.small)
                .help("Lets this desktop app do what ironpet can do on this Mac: change settings, prompts and automations, approve what waits, and read screen text and run commands. On for a desktop app that paired with a code. Turn it off to keep it paired without access.")
                .accessibilityIdentifier("full-control-switch-\(id)")
            Text("Lets this desktop app do what ironpet can do on this Mac: change settings, prompts and automations, approve what waits, and read screen text and run commands. On for a desktop app that paired with a code. Turn it off to keep it paired without access.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A Mac this Mac paired to. It holds no Screen text switch, and Remove stops the sync from here. It has the control switch when it
    /// holds a token of this Mac.
    private func outboundRow(_ peer: SyncPeerRecord, state: SyncPeerState, summary: SyncSummary?, control: String?) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(peer.name)
                Text("Paired from this Mac").font(.caption).foregroundStyle(.secondary)
                statusLine(state, id: peer.nodeID)
                summaryLines(summary, peer: peer.name)
                controlSwitch(control, row: "peer:\(peer.nodeID)")
            }
            Spacer()
            Button("Remove", role: .destructive) { remote.remove(peer: peer.nodeID) }
                .help("Stops syncing with this Mac and tells it to forget this one when it can be reached. Data already synced stays on both.")
        }
    }

    /// What the first sync with this device brought and merged. It shows until the page closes once, then never again.
    @ViewBuilder private func summaryLines(_ summary: SyncSummary?, peer: String) -> some View {
        if let summary {
            ForEach(summary.sentences(peer: peer), id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("device-summary-\(peer)")
        }
    }

    private func statusLine(_ state: SyncPeerState, id: String) -> some View {
        Text(PairedDevices.statusText(state, now: remote.rowsRead)).font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("device-status-\(id)")
    }

    static func detail(_ device: RemoteDevice) -> String {
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        var parts = ["Paired \(device.created.formatted(style))"]
        parts.append(device.lastSeen.map { "last seen \($0.formatted(style))" } ?? "never seen")
        if let origin = device.origin, !origin.isEmpty { parts.append("from \(origin)") }
        return parts.joined(separator: ", ")
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// The sheet of Pair with another Mac: a field for the other Mac's pairing link, then the wait for Allow on that Mac.
struct PairMacSheet: View {
    enum Phase: Equatable {
        case editing
        case connecting
        case waiting
        case paired(String)
        case failed(String)
    }

    @ObservedObject var remote: RemoteController
    @Environment(\.dismiss) private var dismiss
    @State private var link: String
    @State private var phase: Phase
    @State private var task: Task<Void, Never>?

    /// `link` and `phase` start the sheet in a given state, for the screenshot renderer.
    init(remote: RemoteController, link: String = "", phase: Phase = .editing) {
        self.remote = remote
        _link = State(initialValue: link)
        _phase = State(initialValue: phase)
    }

    private var busy: Bool { phase == .connecting || phase == .waiting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with another Mac").font(.headline)
            Text("On the other Mac, open Settings › Devices, turn on the Remote API and press Copy pairing link. Paste the link here.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Pairing link", text: $link, prompt: Text("ironpet://pair?…"))
                .textFieldStyle(.roundedBorder)
                .disabled(busy)
                .onSubmit(pair)
                .accessibilityIdentifier("pair-mac-link")
            status
            HStack {
                Spacer()
                if case .paired = phase {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Pair", action: pair).keyboardShortcut(.defaultAction)
                        .disabled(busy || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .onDisappear { task?.cancel() }
    }

    @ViewBuilder private var status: some View {
        switch phase {
        case .editing: EmptyView()
        case .connecting:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Connecting…") }.font(.caption)
        case .waiting:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Press Allow on the other Mac.") }.font(.caption)
        case .paired(let name):
            Label("Paired with \(name). The two Macs now sync.", systemImage: SharedSymbols.done).font(.caption).foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: SharedSymbols.warning).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pair() {
        guard !busy, !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        phase = .connecting
        let text = link
        task = Task {
            do {
                let name = try await remote.pairWithMac(link: text) { Task { @MainActor in if phase == .connecting { phase = .waiting } } }
                phase = .paired(name)
            } catch is CancellationError {
                phase = .editing
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}


/// Settings → Devices → Pair with a code. A phone that cannot find this Mac asks for it by address and shows a short code. The user types
/// the code, or pastes the link the phone shows, and the Allow bubble with the six digits then appears (issue 704).
struct PairCodeSheet: View {
    @ObservedObject var remote: RemoteController
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var message: String?
    @State private var matched = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with a code").font(.headline)
            Text("On the phone, open Settings › Server › Pair with another server, and choose Enter an address. Type the code it shows, or paste its link.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Code or link", text: $input, prompt: Text("ABCD-EFGH"))
                .textFieldStyle(.roundedBorder)
                .disabled(matched)
                .onSubmit(submit)
                .accessibilityIdentifier("pair-code-field")
            if let message {
                Label(message, systemImage: matched ? SharedSymbols.done : SharedSymbols.warning).font(.caption)
                    .foregroundStyle(matched ? Color.green : Color.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pair-code-message")
            }
            HStack {
                Spacer()
                if matched {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Continue", action: submit).keyboardShortcut(.defaultAction)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func submit() {
        let result = remote.submitShortCode(input)
        matched = result.matched
        message = result.message
    }
}
