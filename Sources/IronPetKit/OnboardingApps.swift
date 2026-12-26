import Foundation

/// What the Apps step shows, worked out from the Composio sign-in and the apps Composio reports as connected.
public struct OnboardingApps: Equatable, Sendable {
    public struct Tile: Equatable, Identifiable, Sendable {
        public let slug: String
        public let name: String
        public init(slug: String, name: String) { self.slug = slug; self.name = name }
        public var id: String { slug }
    }

    /// The apps the step offers. Each slug is in `ComposioMCPClient.catalog`, so signing in already loads their status.
    public static let tiles: [Tile] = [
        Tile(slug: "gmail", name: "Gmail"), Tile(slug: "googlecalendar", name: "Google Calendar"), Tile(slug: "slack", name: "Slack"),
        Tile(slug: "notion", name: "Notion"), Tile(slug: "outlook", name: "Outlook"), Tile(slug: "github", name: "GitHub"),
    ]

    public var signedIn: Bool
    public var signingIn: Bool
    public var connected: Set<String>

    public init(signedIn: Bool = false, signingIn: Bool = false, connected: Set<String> = []) {
        self.signedIn = signedIn
        self.signingIn = signingIn
        self.connected = signedIn ? connected : []
    }

    /// Builds the state from the live Composio state.
    public init(state: ComposioAccount.State, apps: [ComposioApp]) {
        let signedIn: Bool
        let signingIn: Bool
        switch state {
        case .signedOut: (signedIn, signingIn) = (false, false)
        case .signingIn: (signedIn, signingIn) = (false, true)
        case .signedIn: (signedIn, signingIn) = (true, false)
        }
        self.init(signedIn: signedIn, signingIn: signingIn, connected: Set(apps.filter(\.connected).map(\.slug)))
    }

    /// App tiles stay off until the user is signed in, because Composio holds the connections.
    public var tilesEnabled: Bool { signedIn }

    /// Continue needs the sign-in. Skip is always available and is a separate control.
    public var canContinue: Bool { signedIn }

    public func isConnected(_ tile: Tile) -> Bool { connected.contains(tile.slug) }

    public var connectedNames: [String] { Self.tiles.filter(isConnected).map(\.name) }

    /// The line the ready screen shows. Nil when the user is not signed in, which leaves the step unanswered.
    public var answer: String? {
        guard signedIn else { return nil }
        let names = connectedNames
        return names.isEmpty ? "Signed in to Composio" : names.joined(separator: ", ")
    }
}
