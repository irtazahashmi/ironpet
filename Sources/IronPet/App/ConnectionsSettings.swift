import IronPetKit
import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// Settings → Connections: the Composio account and the apps connected through it.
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
    @State private var apiKey = ""
    @State private var showKey = false
    @State private var connecting: String?
    @State private var disconnecting: String?
    @State private var notice: String?

    var body: some View {
        Form {
            accountSection
            if case .signedIn = composio.state { appsSection }
            if let error = composio.error ?? notice {
                Section { Label(error, systemImage: SharedSymbols.warning).foregroundStyle(.orange).font(.caption) }
            }
        }
        .task { if composio.isSignedIn { await composio.refreshApps() } }
    }

    // MARK: Account

    private var accountSection: some View {
        Section {
            switch composio.state {
            case .signedOut:
                Button("Sign up or sign in with Composio") {
                    notice = nil
                    Task { await composio.signIn(browser: ComposioBrowserSignIn.browser()) }
                }
                DisclosureGroup("Use my own API key", isExpanded: $showKey) {
                    SecureField("Composio API key", text: $apiKey)
                    Button("Save key") {
                        composio.saveAPIKey(apiKey)
                        apiKey = ""
                    }
                    .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            case .signingIn:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser…")
                }
            case .signedIn(let account):
                LabeledContent("Signed in as", value: account)
                Button("Sign out") { composio.signOut() }
            }
        } header: {
            Text("Composio")
        } footer: {
            Text("Composio connects your agents to Gmail, Calendar, Slack and more than 1,000 other apps. Signing in opens Composio's page in your browser, where you can also create an account. Composio stores your app connections. IronPet keeps the sign-in in your Keychain and gives it to every agent it runs. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Apps

    private var appsSection: some View {
        Section {
            if composio.apps.isEmpty {
                Text(composio.loadingApps ? "Loading…" : composio.error != nil ? "Could not load which apps are connected. Press Refresh to try again." : "Nothing to show yet. Press Refresh.")
                    .foregroundStyle(.secondary)
            }
            ForEach(composio.apps) { app in
                LabeledContent {
                    if app.connected {
                        Button(disconnecting == app.slug ? "Disconnecting…" : "Disconnect") { disconnect(app) }
                            .disabled(disconnecting != nil)
                            .help(composio.canDisconnectInApp ? "Removes this app's connection from Composio." : "Opens Composio, where connected apps are removed.")
                    } else {
                        Button(connecting == app.slug ? "Opening…" : "Connect") { connect(app) }.disabled(connecting != nil)
                    }
                } label: {
                    Text(app.name)
                    if app.connected, let account = app.account { Text(account).font(.caption).foregroundStyle(.secondary) }
                }
            }
        } header: {
            HStack {
                Text("Apps")
                Spacer()
                Button("Refresh") { Task { await composio.refreshApps() } }.buttonStyle(.link).disabled(composio.loadingApps)
            }
        }
    }

    private static let manageURL = URL(string: "https://platform.composio.dev")!

    private func disconnect(_ app: ComposioApp) {
        guard composio.canDisconnectInApp else { NSWorkspace.shared.open(Self.manageURL); return }
        disconnecting = app.slug
        notice = nil
        Task {
            defer { disconnecting = nil }
            do { try await composio.disconnect(app.slug) } catch { notice = error.localizedDescription }
        }
    }

    private func connect(_ app: ComposioApp) {
        connecting = app.slug
        notice = nil
        Task {
            defer { connecting = nil }
            do { NSWorkspace.shared.open(try await composio.connect(app.slug)) } catch { notice = error.localizedDescription }
        }
    }
}
