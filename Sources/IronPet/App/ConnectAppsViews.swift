import IronPetCore
import SwiftUI

/// The apps half of Settings → Connect apps: the search field, the category chips, the connected count and the grid.
struct ConnectAppsSection: View {
    let screen: ConnectAppsModel
    @Binding var query: String
    @Binding var category: String?
    @Binding var expanded: Set<String>
    @Binding var showConnected: Bool
    @Binding var confirmingSignOut: Bool
    let loading: Bool
    /// The app the flow is opening now.
    let connecting: String?
    /// True while any connect is under way, so a second press waits.
    let busy: Bool
    let disconnecting: String?
    let connect: (String) -> Void
    let disconnect: (String, Connection.Route) -> Void
    let refresh: () -> Void
    let addCustom: () -> Void
    let editCustom: (String) -> Void
    let toggleCustom: (String, Bool) -> Void
    let removeCustom: (String) -> Void
    let signOut: () -> Void
    @State private var removing: String?

    private let columns = [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), spacing: 10, alignment: .top)]

    var body: some View {
        Section {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search apps", text: $query, prompt: Text("Search all \(ComposioCatalog.shared.entries.count.formatted(.number.locale(Locale(identifier: "en_US")))) apps"))
                        .textFieldStyle(.plain).labelsHidden().multilineTextAlignment(.leading)
                        .accessibilityLabel("Search apps").accessibilityIdentifier("connections.search")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                Button { showConnected.toggle() } label: {
                    Label(screen.connectedTitle, systemImage: showConnected ? "chevron.left" : "checkmark.circle")
                }
                .controlSize(.small).fixedSize()
                .accessibilityIdentifier("connections.connected")
            }
            if showConnected {
                connectedList
            } else if screen.isSearching {
                results
            } else {
                chips
                ForEach(screen.sections) { section in sectionView(section) }
            }
        } header: {
            HStack {
                Text("Apps")
                Spacer()
                Button("Add custom server", action: addCustom).buttonStyle(.link).accessibilityIdentifier("connections.addCustom.header")
                Button("Refresh", action: refresh).buttonStyle(.link).disabled(loading)
            }
        }
    }

    // MARK: Front page

    private var chips: some View {
        FlowLayout(spacing: 6) {
            ForEach(screen.chips, id: \.self) { chip in
                let on = category == chip
                Button { category = chip } label: {
                    Text(chip ?? "All").font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 4)
                        .background(on ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(on ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("connections.chip.\(chip ?? "all")")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private func sectionView(_ section: ConnectAppsModel.Section) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(section.category).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if section.hasMore {
                    Button("View all") { expanded.insert(section.category) }.buttonStyle(.link).font(.system(size: 12))
                        .accessibilityIdentifier("connections.viewall.\(section.category)")
                }
            }
            grid(section.shown)
        }
        .padding(.vertical, 2)
    }

    private func grid(_ tiles: [ConnectAppsModel.Tile]) -> some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(tiles) { tile in
                AppTileView(tile: tile, connecting: connecting == tile.slug, disconnecting: disconnecting == tile.slug,
                            busy: busy || disconnecting != nil,
                            connect: { connect(tile.slug) }, disconnect: { disconnect(tile.slug, tile.route) })
            }
        }
    }

    // MARK: Search

    @ViewBuilder private var results: some View {
        let tiles = screen.results
        if tiles.isEmpty {
            Text("No app matches \"\(query.trimmingCharacters(in: .whitespacesAndNewlines))\".").foregroundStyle(.secondary)
        } else {
            grid(tiles)
        }
    }

    // MARK: Connected list

    @ViewBuilder private var connectedList: some View {
        let rows = screen.connectedRows
        let custom = screen.customRows
        if rows.isEmpty && custom.isEmpty {
            Text(loading ? "Loading…" : "No app is connected yet.").foregroundStyle(.secondary)
        }
        ForEach(rows) { row in
            HStack(spacing: 10) {
                AppIcon(slug: row.slug, name: row.name).frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 13.5))
                    Text(row.routeLabel).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    ForEach(row.accounts, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Button(disconnecting == row.slug ? "Disconnecting…" : "Disconnect") { disconnect(row.slug, row.route) }
                    .controlSize(.small).disabled(disconnecting != nil)
                    .accessibilityIdentifier("connections.disconnect.\(row.slug)")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("connections.connected.\(row.slug)")
        }
        ForEach(custom) { row in customRow(row) }
        Button { addCustom() } label: { Label("Add custom server", systemImage: "plus") }
            .accessibilityIdentifier("connections.addCustom")
        if let account = screen.composioRow { composioRow(account) }
    }

    private func customRow(_ row: ConnectAppsModel.CustomRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: row.isCommand ? "terminal" : "server.rack").frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 13.5))
                    Text(row.status).font(.caption).foregroundStyle(row.problem == nil ? Color.secondary : .orange).lineLimit(2)
                        .accessibilityIdentifier("connections.custom.status.\(row.id)")
                }
                Spacer()
                Toggle(row.toggleTitle, isOn: Binding(get: { row.enabled }, set: { toggleCustom(row.id, $0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel(row.toggleTitle).accessibilityIdentifier("connections.custom.toggle.\(row.id)")
                Button("Edit") { editCustom(row.id) }.controlSize(.small).accessibilityIdentifier("connections.custom.edit.\(row.id)")
                Button("Remove") { removing = row.id }.controlSize(.small).accessibilityIdentifier("connections.custom.remove.\(row.id)")
            }
            if removing == row.id {
                HStack {
                    Text("Remove \(row.name) and delete its saved values?").font(.caption)
                    Spacer()
                    Button("Cancel") { removing = nil }.controlSize(.small)
                    Button("Remove", role: .destructive) { removing = nil; removeCustom(row.id) }.controlSize(.small)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connections.custom.\(row.id)")
    }

    /// The Composio account, its API key when one is used, and Sign out. Sign out asks first and names the apps that stop working.
    private func composioRow(_ row: ConnectAppsModel.ComposioAccountRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle").frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Composio account").font(.system(size: 13.5))
                    Text(row.account).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Sign out") { confirmingSignOut = true }.controlSize(.small).disabled(confirmingSignOut)
                    .accessibilityIdentifier("connections.composio.signOut")
            }
            if row.usesAPIKey { APIKeyPicker(use: .composio, label: "API key") }
            if confirmingSignOut {
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.signOutTitle).font(.system(size: 13, weight: .semibold))
                    Text(row.signOutMessage).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { confirmingSignOut = false }.controlSize(.small)
                        Button("Sign out", role: .destructive, action: signOut).controlSize(.small)
                            .accessibilityIdentifier("connections.composio.confirmSignOut")
                    }
                }
                .padding(10).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("connections.composio.signOutConfirmation")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connections.composio")
    }
}

/// One app: its icon, name, one-line description, the sign-in mark and the Connect, Connected or Disconnect control.
struct AppTileView: View {
    let tile: ConnectAppsModel.Tile
    let connecting: Bool
    let disconnecting: Bool
    let busy: Bool
    let connect: () -> Void
    let disconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                AppIcon(slug: tile.slug, name: tile.name).frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tile.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(tile.routeLabel).font(.system(size: 10.5)).foregroundStyle(.secondary).accessibilityIdentifier("connections.route.\(tile.slug)")
                    if let description = tile.description {
                        Text(description).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                if let mark = tile.mark, !tile.connected {
                    Text(mark).font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                } else if tile.connected {
                    Label("Connected", systemImage: "checkmark").font(.system(size: 11.5)).foregroundStyle(.green)
                }
                Spacer(minLength: 0)
                if tile.connected {
                    Button(disconnecting ? "Disconnecting…" : "Disconnect", action: disconnect).controlSize(.small).disabled(busy)
                        .accessibilityIdentifier("connections.disconnect.\(tile.slug)")
                } else {
                    Button(connecting ? "Opening…" : "Connect", action: connect).controlSize(.small).disabled(busy)
                        .accessibilityIdentifier("connections.connect.\(tile.slug)")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connections.app.\(tile.slug)")
    }
}
