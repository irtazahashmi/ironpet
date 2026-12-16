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
                .scaledFont(13, weight: .semibold)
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
        return "ironpet can download Pi, a coding agent, from github.com/badlogic/pi-mono, check it against the published SHA-256 and keep it in ~/.ironpet/agents/builtin.\(size) You also need a model provider (API key or Sign in with ChatGPT) under Settings, General, Built-in agent."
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
                    .scaledFont(12).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Built-in agent download")
            .accessibilityValue(progress.fraction.map { "\(Int($0 * 100)) percent" } ?? progress.phase)
        case .failed(let message):
            Text(message).scaledFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        case .ready(let version):
            Text(version.isEmpty ? "Downloaded." : "Downloaded, Pi \(version).").scaledFont(12).foregroundStyle(.secondary)
        case .notInstalled:
            Text(idleText).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Settings, General: the built-in agent's download, model provider and API key (or ChatGPT sign-in for OpenAI).
struct BuiltinAgentSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject var setup = BuiltinAgentSetup.shared
    @ObservedObject var chatGPT = ChatGPTAccount.shared

    private var provider: BuiltinAgentProvider { BuiltinAgentProvider.resolve(store.config.chat.builtinProvider) }
    private var openAIAuth: BuiltinOpenAIAuth { BuiltinOpenAIAuth.resolve(store.config.chat.builtinOpenAIAuth) }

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
                set: { value in store.update { $0.chat.builtinProvider = value.rawValue } })) {
                ForEach(BuiltinAgentProvider.allCases) { Text($0.displayName).tag($0) }
            }
            if provider == .openai {
                Picker("OpenAI authentication", selection: Binding(
                    get: { openAIAuth },
                    set: { value in store.update { $0.chat.builtinOpenAIAuth = value.rawValue } })) {
                    ForEach(BuiltinOpenAIAuth.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.builtin.openaiAuth")
            }
            if provider == .openai && openAIAuth == .chatGPT {
                LabeledContent("ChatGPT account") {
                    BuiltinChatGPTAuthControls(account: chatGPT, prominent: false, allowSignOut: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("\(provider.displayName) API key") {
                        BuiltinKeyField(provider: provider).frame(maxWidth: 360)
                    }
                    if provider == .anthropic {
                        BuiltinAnthropicCreditsNote()
                    }
                }
            }
        } header: {
            Text("Built-in agent")
        } footer: {
            Text("For a Mac with no coding agent. ironpet downloads Pi and runs it with its own settings and sessions, apart from any Pi you installed. API keys and ChatGPT OAuth tokens live only in the Keychain, never in a file, and reach Pi through an environment variable when a chat starts.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            setup.refresh()
            await setup.loadOffer()
            await chatGPT.loadCredential()
        }
    }

    private var buttonTitle: String {
        if setup.isReady { return "Downloaded" }
        if case .failed = setup.state { return "Try again" }
        return setup.isInstalling ? "Downloading…" : "Download"
    }
}

/// Sign in with ChatGPT controls for the built-in agent, shared by Onboarding and Settings → General.
struct BuiltinChatGPTAuthControls: View {
    @ObservedObject var account: ChatGPTAccount
    var prominent: Bool = false
    var allowSignOut: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch account.state {
            case .signingIn:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in to ChatGPT in your browser…")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Cancel") { account.cancelSignIn() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("builtin.chatgpt.cancel")
                }
            case .signedIn(let label):
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(label).font(.system(size: 12.5, weight: .medium))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Signed in to ChatGPT: \(label)")
                    Spacer(minLength: 8)
                    if allowSignOut {
                        Button("Sign out") { account.signOut() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("builtin.chatgpt.signOut")
                    }
                }
            case .expired(let label):
                let detail = account.error ?? "Your ChatGPT sign-in expired. Sign in again."
                Text(label.map { "\($0): \(detail)" } ?? detail)
                    .font(.system(size: 12)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    signInButton(label: "Sign in again")
                    if allowSignOut {
                        Button("Sign out") { account.signOut() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("builtin.chatgpt.signOut")
                    }
                }
            case .signedOut:
                if let error = account.error, !error.isEmpty {
                    Text(error).font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                signInButton(label: "Sign in with ChatGPT")
            }
        }
    }

    @ViewBuilder
    private func signInButton(label: String) -> some View {
        if prominent {
            Button(label) { Task { await account.signIn() } }
                .buttonStyle(.borderedProminent)
                .pointerCursor()
                .accessibilityIdentifier("builtin.chatgpt.signIn")
        } else {
            Button(label) { Task { await account.signIn() } }
                .buttonStyle(.bordered)
                .pointerCursor()
                .accessibilityIdentifier("builtin.chatgpt.signIn")
        }
    }
}

/// Note shown under the Anthropic API key field explaining Claude Max/Ultra monthly API credits with a Console link.
struct BuiltinAnthropicCreditsNote: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Claude Max and Ultra plans include monthly API credits that pay for calls made with a Console API key.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("Get a key", destination: BuiltinAgentProvider.anthropicKeysURL)
                .font(.system(size: 12, weight: .medium))
                .accessibilityIdentifier("builtin.anthropic.getKey")
        }
    }
}
