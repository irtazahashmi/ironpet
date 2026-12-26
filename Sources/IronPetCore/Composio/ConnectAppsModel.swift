import Foundation
import IronPetKit

/// What the Connect apps screen shows, worked out from the catalogue, the connections made straight to an app's server and the status
/// Composio reported. The Mac's Settings page draws it. The Windows and Linux app mirrors these rules in Rust, and `SPEC.md` lists them.
package struct ConnectAppsModel: Sendable {
    /// The most tiles one category shows before "View all".
    package static let tilesPerSection = 6

    package enum Control: Equatable, Sendable {
        /// Press to connect. A Composio app that needs the Composio sign-in opens its step first.
        case connect
        case connected
    }

    /// The small text under an app's name.
    package static func routeLabel(_ route: Connection.Route) -> String { route == .composio ? "Through Composio" : "Direct" }

    /// The line under the connected list. It says what IronPet keeps and does not hand an agent a credential.
    package static let footer = "IronPet keeps each sign-in in your Keychain and forwards your agents' calls to the app. No agent gets a credential. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not."

    package struct Tile: Equatable, Identifiable, Sendable {
        package var slug: String
        package var name: String
        package var description: String?
        /// The text under the name before Connect, such as "Needs an API key". Nil for a plain browser sign-in.
        package var mark: String?
        package var connected: Bool
        package var control: Control
        /// How the app connects: `direct` to its own server, or `composio`. A Composio-connected app is `composio` whatever the catalogue says.
        package var route: Connection.Route
        package var routeLabel: String { ConnectAppsModel.routeLabel(route) }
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
        /// One label per active Composio account. An account with no label shows as "Connected account". A direct app lists none.
        package var accounts: [String]
        package var route: Connection.Route
        /// The record of a direct connection, which Disconnect removes. Nil for a Composio app.
        package var connectionID: String?
        package var routeLabel: String { ConnectAppsModel.routeLabel(route) }
        package var id: String { connectionID ?? "composio-\(slug)" }
    }

    /// A custom MCP server in the connected list.
    package struct CustomRow: Equatable, Identifiable, Sendable {
        package var id: String
        package var name: String
        /// The address, or the full command line of a local command.
        package var detail: String
        package var isCommand: Bool
        package var enabled: Bool
        /// Why the server cannot be reached, when the last check failed. Nil while it works or before the first check.
        package var problem: String?
        /// The text under the name: the problem, "Off", or the address.
        package var status: String {
            if let problem { return "Cannot be reached: \(problem)" }
            return enabled ? detail : "Off. \(detail)"
        }
        package var toggleTitle: String { enabled ? "Turn off" : "Turn on" }
    }

    /// The Composio row at the end of the connected list, shown while a Composio sign-in or API key is in use.
    package struct ComposioAccountRow: Equatable, Sendable {
        package var account: String
        /// True when an API key is the credential, which shows the key picker.
        package var usesAPIKey: Bool
        /// The connected apps that go through Composio and stop working when the user signs out.
        package var appNames: [String]
        package var signOutTitle: String { "Sign out of Composio?" }
        package var signOutMessage: String {
            let apps = ConnectAppsModel.list(appNames)
            if apps.isEmpty { return "No connected app uses Composio. You can sign in again later." }
            return "\(apps) will stop working until you sign in to Composio again."
        }
    }

    package var signedIn: Bool
    /// The Composio account shown in its row, such as an email. Empty when none is known.
    package var account: String
    package var usesAPIKey: Bool
    package var apps: [ComposioApp]
    package var connections: [Connection]
    /// Why a custom server cannot be reached, by connection id, from the last check.
    package var problems: [String: String]
    /// What the search field holds. Anything but spaces switches the screen to search results.
    package var query: String
    /// The category chip that is on, or nil for All.
    package var category: String?
    /// Categories whose "View all" was pressed.
    package var expanded: Set<String>
    private let catalog: ComposioCatalog

    package init(signedIn: Bool, apps: [ComposioApp], account: String = "", usesAPIKey: Bool = false, connections: [Connection] = [],
                 problems: [String: String] = [:], query: String = "", category: String? = nil, expanded: Set<String> = [],
                 catalog: ComposioCatalog = .shared) {
        self.signedIn = signedIn
        self.account = account
        self.usesAPIKey = usesAPIKey
        self.apps = apps
        self.connections = connections
        self.problems = problems
        self.query = query
        self.category = category
        self.expanded = expanded
        self.catalog = catalog
    }

    package var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The chips: All first, then one per category.
    package var chips: [String?] { [nil] + catalog.categories.map { Optional($0) } }

    /// The direct connection that serves `entry`. Jira and Confluence name the same server, so one connection serves both.
    package func directConnection(for entry: ComposioCatalog.Entry) -> Connection? {
        connections.first { $0.route == .direct && ($0.app == entry.slug || (entry.url != nil && $0.url == entry.url)) }
    }

    private func composioConnected(_ slug: String) -> Bool { signedIn && apps.first { $0.slug == slug }?.connected == true }

    /// How an app is reached now. See `ConnectRoute.effective`.
    package func route(of entry: ComposioCatalog.Entry) -> Connection.Route {
        ConnectRoute.effective(entry: entry, hasDirectConnection: directConnection(for: entry) != nil, composioConnected: composioConnected(entry.slug))
    }

    package func tile(_ entry: ComposioCatalog.Entry) -> Tile {
        let route = route(of: entry)
        let connected = route == .direct ? directConnection(for: entry) != nil : composioConnected(entry.slug)
        // The sign-in marks ("Needs an API key") describe Composio's apps. A direct app signs in with its own page.
        return Tile(slug: entry.slug, name: entry.name, description: entry.description, mark: route == .composio ? entry.signIn.mark : nil,
                    connected: connected, control: connected ? .connected : .connect, route: route)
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

    /// The connected apps: each direct connection, then each app Composio reports as connected (picked or not), in list order. A signed-out
    /// Composio has no apps of its own.
    package var connectedRows: [ConnectedRow] {
        var rows: [ConnectedRow] = []
        for connection in connections where connection.route == .direct {
            let slug = connection.app ?? connection.id
            rows.append(ConnectedRow(slug: slug, name: catalog.entry(slug)?.name ?? connection.name, accounts: [], route: .direct, connectionID: connection.id))
        }
        guard signedIn else { return rows }
        for app in apps.filter(\.connected) {
            let labels = app.accounts.isEmpty ? [app.account ?? "Connected account"] : app.accounts.map { $0.label ?? "Connected account" }
            rows.append(ConnectedRow(slug: app.slug, name: catalog.entry(app.slug)?.name ?? app.name, accounts: labels, route: .composio, connectionID: nil))
        }
        return rows
    }

    /// The custom servers, in the order they were added.
    package var customRows: [CustomRow] {
        connections.filter { $0.route == .custom }.map { connection in
            let detail = connection.command.map { CommandText.line($0, connection.arguments) } ?? connection.url?.absoluteString ?? ""
            return CustomRow(id: connection.id, name: connection.name, detail: detail, isCommand: connection.command != nil, enabled: connection.enabled,
                             problem: problems[connection.id])
        }
    }

    /// The Composio row, or nil with neither a sign-in nor a selected key.
    package var composioRow: ComposioAccountRow? {
        guard signedIn else { return nil }
        let names = connectedRows.filter { $0.route == .composio }.map(\.name)
        return ComposioAccountRow(account: account.isEmpty ? (usesAPIKey ? "your API key" : "your Composio account") : account, usesAPIKey: usesAPIKey, appNames: names)
    }

    /// The slugs of every connected app, whichever way it connects.
    package var connectedSlugs: Set<String> { Set(connectedRows.map(\.slug)) }

    package var connectedCount: Int { connectedRows.count + customRows.count }

    /// The button for the connected count, such as "3 connected".
    package var connectedTitle: String { "\(connectedCount) connected" }

    /// "Gmail", "Gmail and Slack", "Gmail, Slack and Notion".
    package static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}

/// How an app is reached.
package enum ConnectRoute {
    /// A catalogue entry is `direct` only when it names a server. An app Composio already reports as connected stays on Composio unless
    /// the user also connected it directly, so an update never drops a working connection.
    package static func effective(entry: ComposioCatalog.Entry?, hasDirectConnection: Bool, composioConnected: Bool) -> Connection.Route {
        guard let entry, entry.route == .direct, entry.url != nil else { return .composio }
        if hasDirectConnection { return .direct }
        return composioConnected ? .composio : .direct
    }
}

/// A command and its arguments as one line, quoting what has a space.
package enum CommandText {
    package static func line(_ command: String, _ arguments: [String]) -> String {
        ([command] + arguments).map { $0.contains(where: \.isWhitespace) || $0.isEmpty ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }
}
