import IronPetCore
import SwiftUI

/// The chat card that offers the built-in agent's download, shows its progress and, when the download failed, says why and offers
/// a retry. The failure stays until the user retries or dismisses the card, so they can also pick another agent.
struct BuiltinAgentCard: View {
    @ObservedObject var session: ChatViewModel
    @ObservedObject var setup = BuiltinAgentSetup.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Download the built-in agent", systemImage: "arrow.down.circle")
                .font(.system(size: 13, weight: .semibold))
            BuiltinAgentStatus(setup: setup, idleText: introText)
            HStack {
                Button { session.installRuntime() } label: {
                    Text(buttonTitle).frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .pointerCursor()
                .disabled(session.installingRuntime || setup.isInstalling)
                Button("Not now") { session.declineRuntime() }
                    .buttonStyle(.bordered)
                    .pointerCursor()
                    .disabled(session.installingRuntime || setup.isInstalling)
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.4)))
        .task { await setup.loadOffer() }
    }

    private var introText: String {
        let size = setup.offer.map { " The download is \($0.sizeDescription)." } ?? ""
        return "ironpet can download Pi, a coding agent, from github.com/badlogic/pi-mono, check it against the published SHA-256 and keep it in ~/.ironpet/agents/builtin.\(size) You also need a model provider and API key under Settings, General, Built-in agent."
    }

    private var buttonTitle: String {
        if setup.isInstalling { return "Downloading…" }
        if case .failed = setup.state { return "Try again" }
        return "Download"
    }
}

/// The progress bar, or the failure, or the introduction. Shared by the chat card and the Settings section.
struct BuiltinAgentStatus: View {
    @ObservedObject var setup: BuiltinAgentSetup
    let idleText: String

    var body: some View {
        switch setup.state {
        case .installing(let progress):
            VStack(alignment: .leading, spacing: 4) {
                if let fraction = progress.fraction { ProgressView(value: fraction) } else { ProgressView().controlSize(.small) }
                Text(progress.detail.isEmpty ? progress.phase : "\(progress.phase), \(progress.detail)")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Built-in agent download")
            .accessibilityValue(progress.fraction.map { "\(Int($0 * 100)) percent" } ?? progress.phase)
        case .failed(let message):
            Text(message).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        case .ready(let version):
            Text(version.isEmpty ? "Downloaded." : "Downloaded, Pi \(version).").font(.system(size: 12)).foregroundStyle(.secondary)
        case .notInstalled:
            Text(idleText).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Settings, General: the built-in agent's download, model provider and API key.
struct BuiltinAgentSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject var setup = BuiltinAgentSetup.shared
    @State private var key = ""
    @State private var stored = false
    @State private var keyError = false

    private var provider: BuiltinAgentProvider { BuiltinAgentProvider.resolve(store.config.chat.builtinProvider) }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                BuiltinAgentStatus(setup: setup, idleText: "Not downloaded. Choose Built-in agent in the chat, or download it here.")
                HStack {
                    Button(buttonTitle) { Task { await setup.install() } }
                        .disabled(setup.isInstalling || setup.isReady)
                    if case .notInstalled = setup.state, let offer = setup.offer {
                        Text(offer.sizeDescription).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Picker("Model provider", selection: Binding(
                get: { provider },
                set: { value in store.update { $0.chat.builtinProvider = value.rawValue }; loadKeyState() })) {
                ForEach(BuiltinAgentProvider.allCases) { Text($0.displayName).tag($0) }
            }
            LabeledContent("\(provider.displayName) API key") {
                HStack {
                    SecureField("", text: $key, prompt: Text(stored ? "Saved in the Keychain" : "Paste a key"))
                        .labelsHidden().textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                        .accessibilityLabel("\(provider.displayName) API key")
                        .onSubmit(save)
                    Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if stored { Button("Remove", role: .destructive, action: remove) }
                }
            }
            if keyError {
                Text("The Keychain refused the key.").font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Built-in agent")
        } footer: {
            Text("For a Mac with no coding agent. ironpet downloads Pi and runs it with its own settings and sessions, apart from any Pi you installed. The key lives in the Keychain, never in a file, and goes to Pi as an environment variable when a chat starts. Needs the download and a key for the chosen provider.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { setup.refresh(); await setup.loadOffer(); loadKeyState() }
    }

    private var buttonTitle: String {
        if setup.isReady { return "Downloaded" }
        if case .failed = setup.state { return "Try again" }
        return setup.isInstalling ? "Downloading…" : "Download"
    }

    private func loadKeyState() {
        key = ""
        keyError = false
        stored = BuiltinAgent.keys.isSet(provider)
    }

    private func save() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        keyError = !BuiltinAgent.keys.save(trimmed, for: provider)
        key = ""
        stored = BuiltinAgent.keys.isSet(provider)
    }

    private func remove() {
        BuiltinAgent.keys.delete(provider)
        loadKeyState()
    }
}
