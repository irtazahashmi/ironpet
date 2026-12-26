import IronPetKit
import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// The Apps step: connect the main apps. Each tile runs the same connect flow as Settings: a direct app opens its own sign-in, and the
/// first Composio app shows the Composio step first. Every control that changes something is a button the user presses.
struct OnboardingAppsStep: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var flow: ConnectFlow
    @ObservedObject private var composio: ComposioAPI
    @State private var notice: String?

    init(model: OnboardingModel) {
        self.model = model
        _flow = ObservedObject(wrappedValue: model.connect)
        _composio = ObservedObject(wrappedValue: model.composio)
    }

    private var apps: OnboardingAppTiles { model.apps }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            intro
            grid
            footnote
            if let message = composio.error ?? notice ?? flow.message {
                Label(message, systemImage: SharedSymbols.warning).font(.caption).foregroundStyle(.orange).padding(.leading, 40)
                    .accessibilityIdentifier("onboarding.apps.error")
            }
        }
        .task { if composio.isSignedIn { await composio.refreshApps() } }
        // A connection is approved in the browser, so look again when the user comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if composio.isSignedIn, !composio.loadingApps { Task { await composio.refreshApps() } }
        }
        .onChange(of: flow.state) { _, state in
            switch state {
            case .connected: notice = nil; flow.dismiss()
            case .failed(_, let reason): notice = reason; flow.dismiss()
            default: break
            }
        }
        .connectStepSheet(flow)
    }

    // MARK: Intro

    @ViewBuilder private var intro: some View {
        PetBubble { Text("Connect your apps so I can help with mail, calendar and chats.") }
        if apps.connectedNames.isEmpty {
            PetBubble(avatar: false) {
                Text("Each app signs in with your own account. Some connect straight to the app. Others go through **Composio**, which asks you to sign in to it once first.")
            }
        } else {
            PetBubble { Text(summary) }
        }
    }

    private var summary: String {
        let names = apps.connectedNames
        let list = ConnectAppsModel.list(names)
        return names.count == 1 ? "\(list) is connected, so I can start there." : "\(list) are connected."
    }

    private var footnote: some View {
        HStack {
            Label("IronPet keeps each sign-in in your Keychain. You can disconnect any app in Settings.", systemImage: "lock")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer()
            laterButton.font(.system(size: 11.5))
        }
        .padding(.leading, 40)
    }

    /// Leaves the step like Skip apps does.
    private var laterButton: some View {
        Button("I'll do this later in Settings") { model.skip() }
            .buttonStyle(.link)
            .accessibilityIdentifier("onboarding.apps.later")
    }

    // MARK: Tiles

    private var grid: some View {
        let screen = ConnectAppsModel(composio: composio, connections: model.connections)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            ForEach(OnboardingApps.tiles) { tile in
                let entry = ComposioCatalog.shared.entry(tile.slug)
                AppTile(tile: tile, label: entry.map { ConnectAppsModel.routeLabel(screen.route(of: $0)) } ?? "", connected: apps.isConnected(tile),
                        opening: flow.isBusy && flow.slug == tile.slug, busy: flow.isBusy) {
                    notice = nil
                    Task { await flow.start(tile.slug) }
                }
            }
        }
        .padding(.leading, 40)
    }
}

private struct AppTile: View {
    let tile: OnboardingApps.Tile
    /// "Direct" or "Through Composio".
    let label: String
    let connected: Bool
    let opening: Bool
    let busy: Bool
    let connect: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(slug: tile.slug).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 0) {
                Text(tile.name).font(.system(size: 13.5)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(label).font(.system(size: 10.5)).foregroundStyle(.secondary).accessibilityIdentifier("onboarding.apps.route.\(tile.slug)")
            }
            .layoutPriority(-1)
            Spacer(minLength: 4)
            if connected {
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding.apps.tile.\(tile.slug)")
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
