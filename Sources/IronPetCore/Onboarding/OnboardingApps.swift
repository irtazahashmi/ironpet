import Foundation

/// What the Apps step shows, worked out from the Composio sign-in and the apps Composio reports as connected.
package struct OnboardingApps: Equatable {
    package struct Tile: Equatable, Identifiable {
        package let slug: String
        package let name: String
        package var id: String { slug }
    }

    /// The apps the step offers. Each slug is in `ComposioMCPClient.catalog`, so signing in already loads their status.
    package static let tiles: [Tile] = [
        Tile(slug: "gmail", name: "Gmail"), Tile(slug: "googlecalendar", name: "Google Calendar"), Tile(slug: "slack", name: "Slack"),
        Tile(slug: "notion", name: "Notion"), Tile(slug: "outlook", name: "Outlook"), Tile(slug: "github", name: "GitHub"),
    ]

    package var signedIn: Bool
    package var signingIn: Bool
    package var connected: Set<String>

    package init(signedIn: Bool = false, signingIn: Bool = false, connected: Set<String> = []) {
        self.signedIn = signedIn
        self.signingIn = signingIn
        self.connected = signedIn ? connected : []
    }

    /// Builds the state from the live Composio state.
    package init(state: ComposioAPI.State, apps: [ComposioApp]) {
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
    package var tilesEnabled: Bool { signedIn }

    /// Continue needs the sign-in. Skip is always available and is a separate control.
    package var canContinue: Bool { signedIn }

    package func isConnected(_ tile: Tile) -> Bool { connected.contains(tile.slug) }

    package var connectedNames: [String] { Self.tiles.filter(isConnected).map(\.name) }

    /// The line the ready screen shows. Nil when the user is not signed in, which leaves the step unanswered.
    package var answer: String? {
        guard signedIn else { return nil }
        let names = connectedNames
        return names.isEmpty ? "Signed in to Composio" : names.joined(separator: ", ")
    }
}
