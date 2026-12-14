import IronPetCore
import SwiftUI

/// The chat card that offers the one-click Claude Code download (and Bun if Node 22+ is missing), shows its progress,
/// and surfaces any checksum or network failure with retry and Not now.
struct ClaudeAgentCard: View {
    @ObservedObject var session: ChatViewModel
    @ObservedObject var setup = ClaudeAgentSetup.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(setup.needsCLIInstall ? "Download Claude Code" : "Claude Code needs a JavaScript runtime",
                  systemImage: "arrow.down.circle")
                .scaledFont(13, weight: .semibold)
            ClaudeAgentStatus(setup: setup, idleText: introText, showIdleWhenReady: !setup.needsCLIInstall)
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
        .task {
            await setup.refresh()
            await setup.loadOffer()
        }
    }

    private var introText: String {
        if !setup.needsCLIInstall {
            return "ironpet runs Claude Code through a small adapter. It needs Node 22 or newer, which it did not find. It can download Bun \(BunRuntime.version) (\(BunRuntime.sizeDescription)) from github.com/oven-sh/bun, check it against the published SHA-256 and keep it in ~/.ironpet/runtime."
        }
        let size = setup.offer.map { " The download is \($0.sizeDescription)." } ?? ""
        return "ironpet can download Claude Code from downloads.claude.ai, check it against Anthropic's published SHA-256 manifest and keep it in ~/.ironpet/agents/claude.\(size) Sign in with your Claude subscription — no API key needed."
    }

    private var buttonTitle: String {
        if setup.isInstalling || session.installingRuntime { return "Downloading…" }
        if case .failed = setup.state { return "Try again" }
        return setup.needsCLIInstall ? "Download" : "Download Bun"
    }
}

/// The download progress bar, error, ready state, or introduction for Claude Code.
/// Shared by the chat card, onboarding, and Settings → General.
struct ClaudeAgentStatus: View {
    @ObservedObject var setup: ClaudeAgentSetup
    let idleText: String
    /// When `claude` is already installed but the chat card is asking to download Bun, show `idleText` (which
    /// discloses Bun's source, size, SHA-256 and destination) instead of the "Using your installed Claude Code" line.
    var showIdleWhenReady: Bool = false

    var body: some View {
        switch setup.state {
        case .installing(let progress):
            VStack(alignment: .leading, spacing: 4) {
                if let fraction = progress.fraction { ProgressView(value: fraction) } else { ProgressView().controlSize(.small) }
                Text(progress.detail.isEmpty ? progress.phase : "\(progress.phase), \(progress.detail)")
                    .scaledFont(12).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Claude Code download")
            .accessibilityValue(progress.fraction.map { "\(Int($0 * 100)) percent" } ?? progress.phase)
        case .failed(let message):
            Text(message).scaledFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        case .ready(let version):
            if showIdleWhenReady {
                Text(idleText).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                switch setup.source {
                case .userInstalled(let path):
                    Text("Using your installed Claude Code (\(path)).").scaledFont(12).foregroundStyle(.secondary)
                case .managed(let installed):
                    let tag = installed.isEmpty ? version : installed
                    Text(tag.isEmpty ? "Downloaded to ~/.ironpet/agents/claude." : "Downloaded Claude Code \(tag).")
                        .scaledFont(12).foregroundStyle(.secondary)
                case .notInstalled:
                    Text(version.isEmpty ? "Downloaded." : "Downloaded Claude Code \(version).").scaledFont(12).foregroundStyle(.secondary)
                }
            }
        case .notInstalled:
            Text(idleText).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Claude subscription sign-in controls, shared by Onboarding and Settings → General.
struct ClaudeAuthControls: View {
    @ObservedObject var setup: ClaudeAgentSetup
    var prominent: Bool = false
    var allowSignOut: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch setup.authState {
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking Claude sign-in…").font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            case .signingIn:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in to Claude in your browser…").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Cancel") { setup.cancelSignIn() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                terminalFallbackButton
            case .signedIn(let status):
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(status.displaySummary).font(.system(size: 12.5, weight: .medium))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Signed in: \(status.displaySummary)")
                    Spacer(minLength: 8)
                    if allowSignOut {
                        Button("Sign out") { Task { await setup.signOut() } }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("claude.signOut")
                    }
                }
            case .failed(let message):
                Text(message).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    signInButton(label: "Try again")
                    terminalFallbackButton
                }
            case .signedOut, .unknown:
                HStack(spacing: 10) {
                    signInButton(label: "Sign in with Claude")
                    terminalFallbackButton
                }
            }
        }
    }

    @ViewBuilder
    private func signInButton(label: String) -> some View {
        if prominent {
            Button(label) { Task { await setup.signIn() } }
                .buttonStyle(.borderedProminent)
                .pointerCursor()
                .accessibilityIdentifier("claude.signIn")
        } else {
            Button(label) { Task { await setup.signIn() } }
                .buttonStyle(.bordered)
                .pointerCursor()
                .accessibilityIdentifier("claude.signIn")
        }
    }

    private var terminalFallbackButton: some View {
        Button("Sign in in Terminal") { openInTerminal() }
            .buttonStyle(.link)
            .font(.system(size: 12))
            .accessibilityIdentifier("claude.signInTerminal")
    }

    private func openInTerminal() {
        TerminalLauncher.openClaudeSignIn(spawner: setup.spawner)
    }
}

/// Chat sign-in card specialized for Claude Code: runs browser OAuth directly and keeps a Terminal fallback.
struct ClaudeSignInCard: View {
    @ObservedObject var session: ChatViewModel
    @ObservedObject var setup = ClaudeAgentSetup.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Sign in to \(session.agent.name)", systemImage: "person.crop.circle.badge.exclamationmark")
                .scaledFont(13, weight: .semibold)
            if case .signingIn = setup.authState {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in to Claude in your browser…")
                        .scaledFont(12).foregroundStyle(.secondary)
                    Button("Cancel") { setup.cancelSignIn() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else if case .failed(let message) = setup.authState {
                Text(message).scaledFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                ForEach(session.signInOptions) { method in
                    Button(method.name) { session.signIn(method) }
                        .buttonStyle(.borderedProminent)
                        .pointerCursor()
                        .help(method.detail)
                        .disabled(setup.authState.isSigningIn)
                }
                Button("Try again") { session.retryAfterFix() }
                    .buttonStyle(.bordered)
                    .pointerCursor()
                    .disabled(setup.authState.isSigningIn)
            }
            if let subscription = session.signInOptions.first(where: { $0.id == "claude-ai-login" }) {
                Button("Sign in in Terminal") { session.signInInTerminal(subscription) }
                    .buttonStyle(.link)
                    .scaledFont(12)
                    .accessibilityIdentifier("claude.signInTerminal")
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.4)))
    }
}

/// Settings → General: one-click Claude Code download and Claude subscription sign-in (no API key needed).
struct ClaudeAgentSection: View {
    @ObservedObject var setup = ClaudeAgentSetup.shared

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                ClaudeAgentStatus(setup: setup, idleText: "Not downloaded. Use your Claude Desktop / Pro / Max subscription with no API key.")
                if !setup.isReady {
                    HStack {
                        Button(buttonTitle) { Task { await setup.install() } }
                            .disabled(setup.isInstalling)
                            .accessibilityIdentifier("settings.claude.download")
                        if case .notInstalled = setup.state, let offer = setup.offer {
                            Text(offer.sizeDescription).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if setup.isReady {
                LabeledContent("Claude account") {
                    ClaudeAuthControls(setup: setup, prominent: false, allowSignOut: true)
                }
            }
        } header: {
            Text("Claude Code (Claude subscription)")
        } footer: {
            Text("Use a Claude Pro, Max or Team subscription (the same account as Claude Desktop) without an API key. If you do not already have Claude Code installed, ironpet downloads Anthropic's official binary from downloads.claude.ai, verifies its SHA-256 checksum and keeps it in ~/.ironpet/agents/claude. Sign-in happens in your browser through claude.ai; ironpet never sees or stores your credentials.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            await setup.refresh()
            if setup.isReady {
                await setup.refreshAuth()
            } else {
                await setup.loadOffer()
            }
        }
    }

    private var buttonTitle: String {
        if case .failed = setup.state { return "Try again" }
        return setup.isInstalling ? "Downloading…" : "Download Claude Code"
    }
}
