import Foundation

/// Which way a spoken request goes. The desktop agent reads and uses other apps, so it needs desktop control, Accessibility, a model of
/// its own and an unlocked Mac. Without any one of them the words go straight to the main agent, as said and with no screen context.
package enum DesktopRoute: Equatable, Sendable {
    case desktopAgent
    case mainAgent(Why)

    /// What stops the desktop agent. The first one that applies is named, in this order.
    package enum Why: String, Equatable, Sendable {
        case desktopControlOff, locked, noAccessibility, noModel

        /// A short phrase for the log. It never holds the user's words.
        package var logPhrase: String {
            switch self {
            case .desktopControlOff: return "desktop control is off"
            case .locked: return "the Mac is locked"
            case .noAccessibility: return "Accessibility is not granted"
            case .noModel: return "the desktop agent has no model set up"
            }
        }
    }

    package static func choose(desktopControl: Bool, accessibility: Bool, modelReady: Bool, locked: Bool) -> DesktopRoute {
        if !desktopControl { return .mainAgent(.desktopControlOff) }
        if locked { return .mainAgent(.locked) }
        if !accessibility { return .mainAgent(.noAccessibility) }
        if !modelReady { return .mainAgent(.noModel) }
        return .desktopAgent
    }

    package var isMainAgent: Bool { self != .desktopAgent }
}

/// When the voice mode may start, and what ends it. Desktop control is not one of them: the mode works without it.
package enum DesktopModeRule {
    /// Voice notes must be on, because the mode transcribes speech with the voice settings.
    package static func canStart(voiceEnabled: Bool) -> Bool { voiceEnabled }

    /// The mode ends when voice notes go off. Turning desktop control off only changes where requests go.
    package static func endsOnSettings(voiceEnabled: Bool) -> Bool { !voiceEnabled }
}

/// When the microphone must be closed. A call or a meeting recording closes it. A locked Mac does not: the mode keeps listening, and
/// requests go to the main agent without screen context.
package enum DesktopQuiet {
    package static func reason(meetingRecording: Bool, call: Bool, locked _: Bool) -> String? {
        if meetingRecording { return "a meeting recording" }
        return call ? "a call" : nil
    }
}
