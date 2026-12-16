import Foundation

/// An action requested when launching the Apple Watch app from a complication or deep link.
public enum WatchLaunchAction: Equatable, Sendable {
    case startListening
}

/// Deep-link URL routing between the Watch WidgetKit complication and the Watch app.
public enum WatchComplicationRoute {
    public static let scheme = "ironpet-watch"
    public static let voiceURL = URL(string: "ironpet-watch://voice")!

    /// Parses a launch URL into a watch action, matching scheme and host case-insensitively.
    public static func action(for url: URL) -> WatchLaunchAction? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == "voice",
              url.path.isEmpty || url.path == "/" else {
            return nil
        }
        return .startListening
    }
}
