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
            ConnectionsBody(composio: composio, connections: connections, flow: flow, deviceApps: model.deviceApps).formStyle(.grouped)
        } else {
            Form { Text("Connections are not available.").foregroundStyle(.secondary) }.formStyle(.grouped)
        }
    }
}

struct ConnectionsBody: View {
    @ObservedObject var composio: ComposioAPI
    @ObservedObject var connections: ConnectionsAPI
    @ObservedObject var flow: ConnectFlow
    /// The Mac's own Calendar and Reminders. Nil where the app does not offer them.
    var deviceApps: DeviceAppsAPI?
    @State private var disconnecting: String?
    @State private var notice: String?
    @State private var query: String
    @State private var category: String?
    @State private var expanded: Set<String> = []
    @State private var showConnected: Bool
    @State private var confirmingSignOut: Bool
    @State private var problems: [String: String]
    @State private var form: CustomServerForm?

    init(composio: ComposioAPI, connections: ConnectionsAPI, flow: ConnectFlow, deviceApps: DeviceAppsAPI? = nil, query: String = "", category: String? = nil, showConnected: Bool = false,
         confirmingSignOut: Bool = false, problems: [String: String] = [:]) {
        self.composio = composio
        self.connections = connections
        self.flow = flow
        self.deviceApps = deviceApps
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
            if let deviceApps { ThisMacSection(api: deviceApps) }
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

/// Settings → Connect apps → This Mac: Calendar and Reminders on this Mac, each connected by the user. The rows come from `ThisMacModel`.
struct ThisMacSection: View {
    @ObservedObject var api: DeviceAppsAPI

    var body: some View {
        Section {
            ForEach(api.model.rows) { row in
                HStack(spacing: 10) {
                    Image(systemName: row.symbol).frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(.system(size: 13.5))
                        Text(row.status).font(.caption).foregroundStyle(row.control == .openSettings || row.status == ThisMacModel.accessOff ? Color.orange : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if let title = row.buttonTitle, let id = row.buttonIdentifier {
                        Button(title) { press(row) }.controlSize(.small).accessibilityIdentifier(id)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(row.identifier)
            }
        } header: {
            Text(ThisMacModel.heading)
        } footer: {
            Text(ThisMacModel.footer).font(.caption).foregroundStyle(.secondary)
        }
        .task { await api.refresh() }
        // The user may turn the permission on in System Settings and come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await api.refresh() } }
    }

    private func press(_ row: ThisMacModel.Row) {
        switch row.control {
        case .connect: Task { await api.connect(row.app) }
        case .disconnect: api.disconnect(row.app)
        case .openSettings: api.openSystemSettings(row.app)
        case .none: break
        }
    }
}
