import Foundation

/// What the Apps step shows, worked out from the apps that are connected.
public struct OnboardingApps: Equatable, Sendable {
    public struct Tile: Equatable, Identifiable, Sendable {
        public let slug: String
        public let name: String
        public init(slug: String, name: String) { self.slug = slug; self.name = name }
        public var id: String { slug }
    }

    /// The apps the step offers. Each slug is in the catalogue, and Notion connects directly.
    public static let tiles: [Tile] = [
        Tile(slug: "gmail", name: "Gmail"), Tile(slug: "googlecalendar", name: "Google Calendar"), Tile(slug: "slack", name: "Slack"),
        Tile(slug: "notion", name: "Notion"), Tile(slug: "outlook", name: "Outlook"), Tile(slug: "github", name: "GitHub"),
    ]

    /// The slugs of the connected apps, whether each connects directly or through Composio.
    public var connected: Set<String>

    public init(connected: Set<String> = []) {
        self.connected = connected
    }

    /// Every tile can be pressed at once. A Composio app asks for the Composio sign-in in its own step, and a direct app does not.
    public var tilesEnabled: Bool { true }

    /// Continue needs one connected app. Skip is always available and is a separate control.
    public var canContinue: Bool { !connectedNames.isEmpty }

    public func isConnected(_ tile: Tile) -> Bool { connected.contains(tile.slug) }

    public var connectedNames: [String] { Self.tiles.filter(isConnected).map(\.name) }

    /// The line the ready screen shows. Nil when no tile is connected, which leaves the step unanswered.
    public var answer: String? {
        let names = connectedNames
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }
}
