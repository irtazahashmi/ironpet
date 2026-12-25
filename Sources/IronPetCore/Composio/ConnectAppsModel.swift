import Foundation
import IronPetKit

/// What the Connect apps screen shows, worked out from the catalogue and the status Composio reported. The Mac's Settings page draws
/// it, and `desktop/shell-core/src/connections.rs` works the same way for the Windows and Linux app.
package struct ConnectAppsModel: Sendable {
    /// The most tiles one category shows before "View all".
    package static let tilesPerSection = 6

    package enum Control: Equatable, Sendable {
        /// Press to connect. Disabled text is not needed: the screen is signed in.
        case connect
        case connected
        /// Signed out: Connect shows the sign-in prompt instead of opening anything.
        case signIn
    }

    package struct Tile: Equatable, Identifiable, Sendable {
        package var slug: String
        package var name: String
        package var description: String?
        /// The text under the name before Connect, such as "Needs an API key". Nil for a plain browser sign-in.
        package var mark: String?
        package var connected: Bool
        package var control: Control
        package var id: String { slug }
    }

    package struct Section: Equatable, Identifiable, Sendable {
        package var category: String
        package var tiles: [Tile]
        /// At most six tiles, unless the section is expanded or is the only one.
        package var shown: [Tile]
        package var hasMore: Bool { tiles.count > shown.count }
        package var id: String { category }
    }

    /// A connected app in the connected list, with each of its accounts.
    package struct ConnectedRow: Equatable, Identifiable, Sendable {
        package var slug: String
        package var name: String
        /// One label per active account. An account with no label shows as "Connected account".
        package var accounts: [String]
        package var id: String { slug }
    }

    package var signedIn: Bool
    package var apps: [ComposioApp]
    /// What the search field holds. Anything but spaces switches the screen to search results.
    package var query: String
    /// The category chip that is on, or nil for All.
    package var category: String?
    /// Categories whose "View all" was pressed.
    package var expanded: Set<String>
    private let catalog: ComposioCatalog

    package init(signedIn: Bool, apps: [ComposioApp], query: String = "", category: String? = nil, expanded: Set<String> = [],
                 catalog: ComposioCatalog = .shared) {
        self.signedIn = signedIn
        self.apps = apps
        self.query = query
        self.category = category
        self.expanded = expanded
        self.catalog = catalog
    }

    package var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The chips: All first, then one per category.
    package var chips: [String?] { [nil] + catalog.categories.map { Optional($0) } }

    package func tile(_ entry: ComposioCatalog.Entry) -> Tile {
        let status = apps.first { $0.slug == entry.slug }
        let connected = signedIn && status?.connected == true
        return Tile(slug: entry.slug, name: entry.name, description: entry.description, mark: entry.signIn.mark, connected: connected,
                    control: !signedIn ? .signIn : connected ? .connected : .connect)
    }

    /// The category sections of the front page. With a chip on, only that category shows, with every tile.
    package var sections: [Section] {
        catalog.categories.compactMap { name in
            guard category == nil || category == name else { return nil }
            let tiles = catalog.picked(in: name).map(tile)
            let all = category == name || expanded.contains(name)
            return Section(category: name, tiles: tiles, shown: all ? tiles : Array(tiles.prefix(Self.tilesPerSection)))
        }
    }

    /// The search results: up to 50 apps from the whole catalogue, best match first.
    package var results: [Tile] { catalog.search(query).map(tile) }

    /// The apps Composio reports as connected, picked or not, in the order of the list. A signed-out screen has none.
    package var connectedRows: [ConnectedRow] {
        guard signedIn else { return [] }
        return apps.filter(\.connected).map { app in
            let labels = app.accounts.isEmpty ? [app.account ?? "Connected account"] : app.accounts.map { $0.label ?? "Connected account" }
            return ConnectedRow(slug: app.slug, name: catalog.entry(app.slug)?.name ?? app.name, accounts: labels)
        }
    }

    package var connectedCount: Int { connectedRows.count }

    /// The button for the connected count, such as "3 connected".
    package var connectedTitle: String { "\(connectedCount) connected" }
}
