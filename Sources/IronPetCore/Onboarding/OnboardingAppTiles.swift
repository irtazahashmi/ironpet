import Foundation
import IronPetKit

/// What the Mac's first-run Apps step shows: the six tiles of `OnboardingApps`, marked connected whichever way each connects (directly
/// or through Composio). Every tile can be pressed at once, because a direct app needs no Composio sign-in and the first Composio app
/// shows the Composio step. The iPhone keeps `OnboardingApps`, which waits for the Composio sign-in.
public struct OnboardingAppTiles: Equatable, Sendable {
    /// The slugs of the connected apps.
    public var connected: Set<String>

    public init(connected: Set<String> = []) { self.connected = connected }

    public var tiles: [OnboardingApps.Tile] { OnboardingApps.tiles }

    public func isConnected(_ tile: OnboardingApps.Tile) -> Bool { connected.contains(tile.slug) }

    public var connectedNames: [String] { tiles.filter(isConnected).map(\.name) }

    /// Continue needs one connected tile. Skip is always available and is a separate control.
    public var canContinue: Bool { !connectedNames.isEmpty }

    /// The line the ready screen shows. Nil when no tile is connected, which leaves the step unanswered.
    public var answer: String? {
        let names = connectedNames
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }
}
