import Foundation

/// What the one voice button of the composer does. A swipe on the button switches it, and the last shown mode is kept per device.
public enum VoiceButtonMode: String, Sendable, CaseIterable {
    case dictate
    case voiceMode

    public static let defaultsKey = "voiceButtonMode"

    /// The other mode.
    public var other: VoiceButtonMode { self == .dictate ? .voiceMode : .dictate }

    /// The mode after a swipe. A swipe does nothing while a recording or voice mode runs, so the button cannot change under a tap
    /// that is about to stop it.
    public func switched(busy: Bool) -> VoiceButtonMode { busy ? self : other }

    public var symbol: String { self == .dictate ? "mic.fill" : "waveform" }

    public var label: String { self == .dictate ? "Dictate" : "Voice mode" }

    /// The VoiceOver action that offers the other mode.
    public var switchActionName: String { other == .dictate ? "Switch to dictation" : "Switch to voice mode" }

    /// The saved mode, Dictate the first time and for a value this version does not know.
    public static func load(_ defaults: UserDefaults = .standard) -> VoiceButtonMode {
        defaults.string(forKey: defaultsKey).flatMap(VoiceButtonMode.init(rawValue:)) ?? .dictate
    }

    public func save(_ defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.defaultsKey) }
}

/// Adds up the scroll deltas of one two-finger trackpad gesture and says, when the fingers lift, whether it was a horizontal swipe.
public struct HorizontalSwipeTracker: Sendable {
    /// How far the fingers travel, in points, before a gesture counts as a swipe.
    public static let threshold: Double = 30

    private var dx = 0.0
    private var dy = 0.0

    public init() {}

    public mutating func add(dx: Double, dy: Double) {
        self.dx += dx
        self.dy += dy
    }

    /// Ends the gesture. True when it went mostly sideways and far enough.
    public mutating func finish() -> Bool {
        defer { dx = 0; dy = 0 }
        return abs(dx) >= Self.threshold && abs(dx) > abs(dy) * 2
    }
}
