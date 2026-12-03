import IronPetKit
import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// The Apps step: sign up or in with Composio, then connect the main apps. Every control that changes something is a button the
/// user presses; nothing connects by itself.
struct OnboardingAppsStep: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var composio: ComposioAPI
    @State private var connecting: String?
    @State private var notice: String?

    private var apps: OnboardingApps { OnboardingApps(state: composio.state, apps: composio.apps) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if apps.signedIn { signedIn } else { signedOut }
            grid
            if apps.signedIn { footnote }
            if let message = composio.error ?? notice {
                Label(message, systemImage: SharedSymbols.warning).font(.caption).foregroundStyle(.orange).padding(.leading, 40)
                    .accessibilityIdentifier("onboarding.apps.error")
            }
        }
        .task { if composio.isSignedIn { await composio.refreshApps() } }
        // A connection is approved in the browser, so look again when the user comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if composio.isSignedIn, !composio.loadingApps { Task { await composio.refreshApps() } }
        }
    }

    // MARK: Signed out

    @ViewBuilder private var signedOut: some View {
        PetBubble { Text("Connect your apps so I can help with mail, calendar and chats.") }
        PetBubble(avatar: false) {
            Text("I use **Composio** for this. It handles the sign-in with each app, so I can read and act only where you allow it.")
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if apps.signingIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in in your browser…")
                    }
                    Spacer()
                    Button("Cancel") { cancelSignIn() }.buttonStyle(.link).accessibilityIdentifier("onboarding.apps.cancel")
                } else {
                    Button { signIn() } label: { Label("Sign up or sign in with Composio", systemImage: "powerplug") }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .accessibilityIdentifier("onboarding.apps.signIn")
                }
                Spacer()
                laterButton
            }
            Label("Composio stores the connections. IronPet never sees your passwords, and you can disconnect any app from Composio or from Settings.",
                  systemImage: "lock")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
        .padding(14)
        .cardBackground()
        .padding(.leading, 40)
    }

    /// Visible whether signed out, signing in or signed in, as the brief asks. It leaves the step like Skip apps does.
    private var laterButton: some View {
        Button("I'll do this later in Settings") { model.skip() }
            .buttonStyle(.link)
            .accessibilityIdentifier("onboarding.apps.later")
    }

    // MARK: Signed in

    @ViewBuilder private var signedIn: some View {
        PetBubble { Text("Connect your apps so I can help with mail, calendar and chats.") }.opacity(0.55)
        HStack { Spacer(); UserBubble(text: "Signed in with Composio") }
        PetBubble { Text(summary) }
        if apps.connected.count < OnboardingApps.tiles.count {
            PetBubble(avatar: false) { Text("Want to add the others now? Each one opens its own sign-in page.") }
        }
    }

    private var summary: String {
        let names = apps.connectedNames
        switch names.count {
        case 0: return "You're in. Pick the apps you want me to use."
        case 1: return "You're in. \(names[0]) is connected, so I can start there."
        default: return "You're in. \(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1]) are connected."
        }
    }

    private var footnote: some View {
        HStack {
            Label("Connections live in your Composio account. Manage or remove them any time.", systemImage: "lock")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer()
            Button("Manage in Composio") { NSWorkspace.shared.open(Self.manageURL) }.buttonStyle(.link).font(.system(size: 11.5))
            laterButton.font(.system(size: 11.5))
        }
        .padding(.leading, 40)
    }

    // MARK: Tiles

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            ForEach(OnboardingApps.tiles) { tile in
                AppTile(tile: tile, connected: apps.isConnected(tile), enabled: apps.tilesEnabled, opening: connecting == tile.slug,
                        busy: connecting != nil) { connect(tile) }
            }
        }
        .padding(.leading, 40)
    }

    // MARK: Actions

    private static let manageURL = URL(string: "https://platform.composio.dev")!

    private func signIn() {
        notice = nil
        Task { await composio.signIn(browser: ComposioBrowserSignIn.browser()) }
    }

    private func cancelSignIn() {
        notice = nil
        composio.cancelSignIn()
    }

    private func connect(_ tile: OnboardingApps.Tile) {
        connecting = tile.slug
        notice = nil
        Task {
            defer { connecting = nil }
            do { NSWorkspace.shared.open(try await composio.connect(tile.slug)) } catch { notice = error.localizedDescription }
        }
    }
}

private struct AppTile: View {
    let tile: OnboardingApps.Tile
    let connected: Bool
    let enabled: Bool
    let opening: Bool
    let busy: Bool
    let connect: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(slug: tile.slug).frame(width: 28, height: 28)
            Text(tile.name).font(.system(size: 13.5)).lineLimit(2).fixedSize(horizontal: false, vertical: true).layoutPriority(-1)
            Spacer(minLength: 4)
            if !enabled {
                Text("Sign in first").font(.system(size: 11)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule()).fixedSize()
            } else if connected {
                Label("Connected", systemImage: "checkmark").font(.system(size: 11.5)).foregroundStyle(.green).fixedSize()
                    .accessibilityIdentifier("onboarding.apps.connected.\(tile.slug)")
            } else {
                Button(opening ? "Opening…" : "Connect", action: connect)
                    .controlSize(.small).disabled(busy)
                    .accessibilityIdentifier("onboarding.apps.connect.\(tile.slug)")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 10)
        .frame(minHeight: 50)
        .cardBackground()
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding.apps.tile.\(tile.slug)")
    }
}

/// The app's own icon from `Resources/app-icons`, copied into the bundle by `scripts/bundle.sh`. A run from `swift run` or the
/// preview renderer reads the repo folder instead. A missing file draws the app's initial.
private struct AppIcon: View {
    let slug: String

    var body: some View {
        if let image = Self.image(slug) {
            Image(nsImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 7))
        } else {
            RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.1))
                .overlay(Text(slug.prefix(1).uppercased()).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary))
        }
    }

    private static func image(_ slug: String) -> NSImage? {
        for ext in ["svg", "png"] {
            let bundled = Bundle.main.url(forResource: slug, withExtension: ext, subdirectory: "app-icons")
            let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/app-icons/\(slug).\(ext)")
            for url in [bundled, local].compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
                if let image = NSImage(contentsOf: url) { return image }
            }
        }
        return nil
    }
}

private struct UserBubble: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 13.5)).foregroundStyle(.white)
            .padding(.horizontal, 13).padding(.vertical, 9)
            .background(Color.accentColor, in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16))
    }
}
