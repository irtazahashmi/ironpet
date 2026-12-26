import IronPetKit
import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// Settings → Connect apps: the Composio account, a grid of picked apps and a search over the whole catalogue.
struct ConnectionsSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let composio = model.composio {
            ConnectionsBody(composio: composio).formStyle(.grouped)
        } else {
            Form { Text("Connections are not available.").foregroundStyle(.secondary) }.formStyle(.grouped)
        }
    }
}

struct ConnectionsBody: View {
    @ObservedObject var composio: ComposioAPI
    @State private var connecting: String?
    @State private var disconnecting: String?
    @State private var notice: String?
    @State private var query: String
    @State private var category: String?
    @State private var expanded: Set<String> = []
    @State private var showConnected: Bool
    @State private var promptSignIn: Bool
    /// Apps whose sign-in page was opened. Coming back to ironpet checks them, and the check ends when they connect.

    init(composio: ComposioAPI, query: String = "", category: String? = nil, showConnected: Bool = false, promptSignIn: Bool = false) {
        self.composio = composio
        _query = State(initialValue: query)
        _category = State(initialValue: category)
        _showConnected = State(initialValue: showConnected)
        _promptSignIn = State(initialValue: promptSignIn)
    }

    private var screen: ConnectAppsModel {
        ConnectAppsModel(signedIn: composio.isSignedIn, apps: composio.apps, query: query, category: category, expanded: expanded)
    }

    var body: some View {
        Form {
            accountSection
            ConnectAppsSection(screen: screen, query: $query, category: $category, expanded: $expanded, showConnected: $showConnected,
                               promptSignIn: promptSignIn, loading: composio.loadingApps, connecting: connecting, disconnecting: disconnecting,
                               connect: connect, disconnect: disconnect, signIn: signIn, refresh: { Task { await composio.refreshApps() } })
            if let error = composio.error ?? notice {
                Section { Label(error, systemImage: SharedSymbols.warning).foregroundStyle(.orange).font(.caption) }
            }
        }
        .task { if composio.isSignedIn { await composio.refreshApps() } }
        // The user approves an app in the browser, so coming back to ironpet is when its status has changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard composio.isSignedIn, !composio.loadingApps else { return }
            Task { await composio.refreshApps() }
        }
        .onChange(of: composio.isSignedIn) { _, signedIn in if signedIn { promptSignIn = false } }
    }

    // MARK: Account

    private var accountSection: some View {
        Section {
            switch composio.state {
            case .signedOut:
                Button("Sign up or sign in with Composio", action: signIn)
                APIKeyPicker(use: .composio, label: "Use my own API key")
            case .signingIn:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser…")
                }
            case .signedIn(let account):
                LabeledContent("Signed in as", value: account)
                if composio.usesAPIKey { APIKeyPicker(use: .composio, label: "API key") }
                Button("Sign out") { composio.signOut(); showConnected = false }
            }
        } header: {
            Text("Composio")
        } footer: {
            Text("Composio connects your agents to Gmail, Calendar, Slack and more than 2,500 other apps. Signing in opens Composio's page in your browser, where you can also create an account. Composio stores your app connections. IronPet keeps the sign-in in your Keychain and gives it to every agent it runs. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func signIn() {
        notice = nil
        Task { await composio.signIn(browser: ComposioBrowserSignIn.browser()) }
    }

    // MARK: Actions

    private static let manageURL = URL(string: "https://platform.composio.dev")!

    /// Signed out, Connect only shows the sign-in prompt. Nothing is opened and nothing is sent.
    private func connect(_ slug: String) {
        guard composio.isSignedIn else { promptSignIn = true; return }
        connecting = slug
        notice = nil
        Task {
            defer { connecting = nil }
            do {
                switch try await composio.connect(slug) {
                case .connected: break
                case .link(let url):
                    NSWorkspace.shared.open(url)
                    Task { _ = await composio.watchConnection(slug) }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    /// Removes the app's accounts in the app. Composio's page opens only when the remove fails.
    private func disconnect(_ slug: String) {
        disconnecting = slug
        notice = nil
        Task {
            defer { disconnecting = nil }
            do { try await composio.disconnect(slug) } catch {
                notice = "\(error.localizedDescription) Composio's page, where connected apps are removed, is open."
                NSWorkspace.shared.open(Self.manageURL)
            }
        }
    }
}
