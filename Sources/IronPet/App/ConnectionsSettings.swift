import IronPetKit
import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// Settings → Connect apps: one catalogue of apps, each connected with the user's own account, direct or through Composio, plus
/// custom MCP servers. The Composio account sits in a row at the end of the connected list.
struct ConnectionsSettings: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let composio = model.composio, let connections = model.connections, let flow = model.connectFlow {
            ConnectionsBody(composio: composio, connections: connections, flow: flow).formStyle(.grouped)
        } else {
            Form { Text("Connections are not available.").foregroundStyle(.secondary) }.formStyle(.grouped)
        }
    }
}

struct ConnectionsBody: View {
    @ObservedObject var composio: ComposioAPI
    @ObservedObject var connections: ConnectionsAPI
    @ObservedObject var flow: ConnectFlow
    @State private var disconnecting: String?
    @State private var notice: String?
    @State private var query: String
    @State private var category: String?
    @State private var expanded: Set<String> = []
    @State private var showConnected: Bool
    @State private var confirmingSignOut: Bool
    @State private var problems: [String: String]
    @State private var form: CustomServerForm?

    init(composio: ComposioAPI, connections: ConnectionsAPI, flow: ConnectFlow, query: String = "", category: String? = nil, showConnected: Bool = false,
         confirmingSignOut: Bool = false, problems: [String: String] = [:]) {
        self.composio = composio
        self.connections = connections
        self.flow = flow
        _query = State(initialValue: query)
        _category = State(initialValue: category)
        _showConnected = State(initialValue: showConnected)
        _confirmingSignOut = State(initialValue: confirmingSignOut)
        _problems = State(initialValue: problems)
    }

    private var screen: ConnectAppsModel {
        ConnectAppsModel(composio: composio, connections: connections, problems: problems, query: query, category: category, expanded: expanded)
    }

    var body: some View {
        Form {
            ConnectAppsSection(screen: screen, query: $query, category: $category, expanded: $expanded, showConnected: $showConnected,
                               confirmingSignOut: $confirmingSignOut, loading: composio.loadingApps,
                               connecting: flow.isBusy ? flow.slug : nil, busy: flow.isBusy, disconnecting: disconnecting,
                               connect: connect, disconnect: disconnect, refresh: refresh, addCustom: { form = makeForm(editing: nil) },
                               editCustom: { form = makeForm(editing: $0) }, toggleCustom: { connections.setEnabled($0, $1) },
                               removeCustom: { id in Task { await connections.remove(id) } },
                               signOut: { composio.signOut(); confirmingSignOut = false })
            if let message = flowMessage {
                Section { Label(message, systemImage: flow.isBusy ? "hourglass" : SharedSymbols.warning).foregroundStyle(flow.isBusy ? Color.secondary : .orange).font(.caption) }
            }
            Section {
            } footer: {
                Text(ConnectAppsModel.footer).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { if composio.isSignedIn { await composio.refreshApps() } }
        .task(id: connections.connections.map(\.id)) { problems = await connections.problems() }
        // The user approves an app in the browser, so coming back to ironpet is when its status has changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard composio.isSignedIn, !composio.loadingApps else { return }
            Task { await composio.refreshApps() }
        }
        .onChange(of: flow.state) { _, state in
            // A finished connect shows on the tile. A failure stays on screen until the next press.
            if case .connected = state { notice = nil; flow.dismiss() }
        }
        .connectStepSheet(flow)
        .sheet(isPresented: Binding(get: { form != nil }, set: { if !$0 { form = nil } })) {
            if let form { CustomServerSheet(form: form) { self.form = nil } }
        }
    }

    private var flowMessage: String? {
        if let message = composio.error ?? notice { return message }
        return flow.message
    }

    // MARK: Actions

    private static let manageURL = URL(string: "https://platform.composio.dev")!

    private func makeForm(editing id: String?) -> CustomServerForm {
        CustomServerForm(connections: connections, browser: { BrowserSignIn.browser() }, editing: id)
    }

    private func refresh() {
        Task {
            if composio.isSignedIn { await composio.refreshApps() }
            problems = await connections.problems()
        }
    }

    /// A direct app opens its own sign-in. The first Composio app opens the Composio step, then goes on to its own page.
    private func connect(_ slug: String) {
        notice = nil
        flow.dismiss()
        Task { await flow.start(slug) }
    }

    /// A direct app is revoked and removed here. A Composio app's accounts are removed in the app, and Composio's page opens only when
    /// that fails.
    private func disconnect(_ slug: String, _ route: Connection.Route) {
        disconnecting = slug
        notice = nil
        Task {
            defer { disconnecting = nil }
            if route == .direct {
                if let connection = connections.directConnection(for: slug) { await connections.remove(connection.id) }
                return
            }
            do { try await composio.disconnect(slug) } catch {
                notice = "\(error.localizedDescription) Composio's page, where connected apps are removed, is open."
                NSWorkspace.shared.open(Self.manageURL)
            }
        }
    }
}
