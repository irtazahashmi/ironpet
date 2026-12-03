import Foundation

/// How the phone is used. A remote is paired with IronPet on a Mac. A standalone phone runs its own agent and needs no computer.
public enum UsageMode: String, Codable, Sendable, Equatable {
    case remote
    case standalone
}

/// Keeps the user's choice between launches. Switching modes changes only this value, so the stores of the other mode stay on the phone.
public struct UsageModeStore {
    public static let defaultsKey = "usage-mode"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The saved choice, or nil on a fresh install.
    public var mode: UsageMode? {
        get { defaults.string(forKey: Self.defaultsKey).flatMap(UsageMode.init(rawValue:)) }
        nonmutating set {
            if let newValue { defaults.set(newValue.rawValue, forKey: Self.defaultsKey) } else { defaults.removeObject(forKey: Self.defaultsKey) }
        }
    }

    /// The mode to start in. A phone that already paired with a Mac before this setting existed stays a remote.
    public func startingMode(hasPairedDevice: Bool) -> UsageMode? {
        if let mode { return mode }
        return hasPairedDevice ? .remote : nil
    }
}
