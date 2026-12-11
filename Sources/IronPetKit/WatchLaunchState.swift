import Foundation

/// What the watch app's first screen shows. Task A has only the unpaired state, because pairing arrives later.
public enum WatchLaunchState: Equatable, Sendable {
    case notPaired
    case paired

    /// A watch with no stored device token, or an empty one, is not paired.
    public static func resolve(token: String?) -> WatchLaunchState {
        guard let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .notPaired }
        return .paired
    }

    public var title: String {
        switch self {
        case .notPaired: "Not paired"
        case .paired: "Paired"
        }
    }

    public var detail: String {
        switch self {
        case .notPaired: "Open IronPet on your iPhone to pair this watch."
        case .paired: "Connected to your Mac."
        }
    }
}
