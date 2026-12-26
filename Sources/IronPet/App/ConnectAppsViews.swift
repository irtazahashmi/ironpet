import IronPetCore
import SwiftUI

/// The apps half of Settings → Connect apps: the search field, the category chips, the connected count and the grid.
struct ConnectAppsSection: View {
    let screen: ConnectAppsModel
    @Binding var query: String
    @Binding var category: String?
    @Binding var expanded: Set<String>
    @Binding var showConnected: Bool
    let promptSignIn: Bool
    let loading: Bool
    let connecting: String?
    let disconnecting: String?
    let connect: (String) -> Void
    let disconnect: (String) -> Void
    let signIn: () -> Void
    let refresh: () -> Void

    private let columns = [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), spacing: 10, alignment: .top)]

    var body: some View {
        Section {
            if promptSignIn && !screen.signedIn {
                HStack {
                    Label("Sign in to Composio to connect apps.", systemImage: "person.crop.circle").font(.callout)
                    Spacer()
                    Button("Sign in", action: signIn).controlSize(.small)
                }
                .accessibilityIdentifier("connections.signin-prompt")
            }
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
                if screen.signedIn {
                    Button { showConnected.toggle() } label: {
                        Label(screen.connectedTitle, systemImage: showConnected ? "chevron.left" : "checkmark.circle")
                    }
                    .controlSize(.small).fixedSize()
                    .accessibilityIdentifier("connections.connected")
                }
            }
            if showConnected && screen.signedIn {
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
                if screen.signedIn { Button("Refresh", action: refresh).buttonStyle(.link).disabled(loading) }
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
                            busy: connecting != nil || disconnecting != nil,
                            connect: { connect(tile.slug) }, disconnect: { disconnect(tile.slug) })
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
        if rows.isEmpty {
            Text(loading ? "Loading…" : "No app is connected yet.").foregroundStyle(.secondary)
        }
        ForEach(rows) { row in
            HStack(spacing: 10) {
                AppIcon(slug: row.slug, name: row.name).frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 13.5))
                    ForEach(row.accounts, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Button(disconnecting == row.slug ? "Disconnecting…" : "Disconnect") { disconnect(row.slug) }
                    .controlSize(.small).disabled(disconnecting != nil)
                    .accessibilityIdentifier("connections.disconnect.\(row.slug)")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("connections.connected.\(row.slug)")
        }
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
