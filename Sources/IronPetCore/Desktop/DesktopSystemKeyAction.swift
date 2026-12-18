import Foundation

/// The keys `system_key` can press, a fixed list. They go to the whole system (volume, brightness and media keys, Spotlight, Mission
/// Control and the app switcher), never to one app, and they type, send and quit nothing, so they need no approval.
package enum DesktopSystemKeyAction: String, CaseIterable {
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case mute
    case brightnessUp = "brightness_up"
    case brightnessDown = "brightness_down"
    case playPause = "play_pause"
    case nextTrack = "next_track"
    case previousTrack = "previous_track"
    case appSwitcher = "app_switcher"
    case spotlight
    case missionControl = "mission_control"

    /// The names the tool takes, in the order of the cases.
    package static var names: [String] { allCases.map(\.rawValue) }

    /// Trims, lowercases, and turns `-` and spaces into `_`, so "Volume Down" and "volume-down" are `volume_down`.
    package static func parse(_ raw: String) -> Result<DesktopSystemKeyAction, DesktopKeys.KeyError> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        if let action = DesktopSystemKeyAction(rawValue: name) { return .success(action) }
        return .failure(DesktopKeys.KeyError("\"\(raw)\" is not a system key. Use one of: \(names.joined(separator: ", ")). For a key in one app use key."))
    }

    /// The NX key code of a media or brightness key.
    package var mediaCode: UInt16? {
        switch self {
        case .volumeUp: return 0
        case .volumeDown: return 1
        case .brightnessUp: return 2
        case .brightnessDown: return 3
        case .mute: return 7
        case .playPause: return 16
        case .nextTrack: return 17
        case .previousTrack: return 18
        case .appSwitcher, .spotlight, .missionControl: return nil
        }
    }

    /// Volume and brightness keys repeat with `count`. The others press once.
    package var repeats: Bool {
        switch self {
        case .volumeUp, .volumeDown, .brightnessUp, .brightnessDown: return true
        default: return false
        }
    }

    /// The result reads the output volume back.
    package var readsVolume: Bool { self == .volumeUp || self == .volumeDown || self == .mute }

    /// Another app may be in front afterwards.
    package var switchesFront: Bool { self == .appSwitcher || self == .spotlight || self == .missionControl }

    package var spoken: String {
        switch self {
        case .volumeUp: return "volume up"
        case .volumeDown: return "volume down"
        case .mute: return "mute"
        case .brightnessUp: return "brightness up"
        case .brightnessDown: return "brightness down"
        case .playPause: return "play or pause"
        case .nextTrack: return "next track"
        case .previousTrack: return "previous track"
        case .appSwitcher: return "the app switcher"
        case .spotlight: return "Spotlight"
        case .missionControl: return "Mission Control"
        }
    }

    /// How many times a key presses for `count`: 1 to 16 for volume and brightness, once for every other key.
    package func presses(count: Int?) -> Int { repeats ? min(max(count ?? 1, 1), 16) : 1 }

    package func events(count: Int?) -> [DesktopKeyEvent] {
        if let code = mediaCode {
            return (0..<presses(count: count)).flatMap { _ in
                [true, false].map { DesktopKeyEvent(kind: .media, keyCode: code, down: $0, flags: []) }
            }
        }
        switch self {
        case .spotlight:
            return DesktopKeySequence.events(for: DesktopKeyStroke(keyCode: DesktopSystemKeys.spaceCode, flags: .maskCommand, label: "cmd+space"))
        case .missionControl:
            return [true, false].map { DesktopKeyEvent(kind: .key, keyCode: DesktopSystemKeys.missionControlCode, down: $0, flags: []) }
        default:
            return DesktopKeySequence.events(for: DesktopKeyStroke(keyCode: DesktopSystemKeys.tabCode, flags: .maskCommand, label: "cmd+tab"))
        }
    }

    /// The result of an action that does not read the volume back.
    package func doneText(presses: Int) -> String {
        switch self {
        case .brightnessUp, .brightnessDown:
            return "Pressed \(spoken) \(presses == 1 ? "once" : "\(presses) times"). ironpet cannot read the brightness back."
        case .playPause: return "Sent play or pause to the Mac's media controls."
        case .nextTrack: return "Sent next track to the Mac's media controls."
        case .previousTrack: return "Sent previous track to the Mac's media controls."
        case .spotlight: return "Sent Cmd+Space for Spotlight. " + DesktopSystemKeys.afterNote
        case .missionControl: return "Sent the Mission Control key. " + DesktopSystemKeys.afterNote
        case .appSwitcher: return "Switched to the previous app with Cmd+Tab. " + DesktopSystemKeys.afterNote
        case .volumeUp, .volumeDown, .mute: return "Pressed \(spoken)."
        }
    }
}

/// The Mac's output volume, 0 to 1, and whether the output is muted.
package struct DesktopOutputVolume: Equatable {
    package var level: Double
    package var muted: Bool

    package init(level: Double, muted: Bool = false) {
        self.level = level
        self.muted = muted
    }
}

/// Reads the output volume of the default output device. Nil when the device does not report it. The Mac adapter implements it with CoreAudio.
package protocol DesktopVolumeReader: AnyObject {
    func outputVolume() -> DesktopOutputVolume?
}

/// The text a volume key answers with: the real level after the key, so the helper does not say it worked when nothing moved.
package enum DesktopVolumeReport {
    static func percent(_ level: Double) -> Int { Int((level * 100).rounded()) }

    package static func text(action: DesktopSystemKeyAction, presses: Int, before: DesktopOutputVolume?, after: DesktopOutputVolume?) -> (text: String, ok: Bool) {
        guard let after else {
            return ("Pressed \(action.spoken) \(presses == 1 ? "once" : "\(presses) times"). The output device does not report its volume, so the level is unknown.", true)
        }
        let now = percent(after.level)
        switch action {
        case .mute:
            if let before, before.muted == after.muted {
                return ("The mute state stayed \(after.muted ? "muted" : "on"). The key did not reach the system, or the output device has no mute.", false)
            }
            return after.muted ? ("Sound is muted. The volume under it is \(now)%.", true) : ("Sound is on at \(now)%.", true)
        default:
            guard let before else { return ("Volume is \(now)% now.", true) }
            let was = percent(before.level)
            let moved = abs(after.level - before.level) > 0.0005
            if moved { return ("Volume is \(now)% now (was \(was)%).", true) }
            if action == .volumeDown, after.level <= 0.005 { return ("Volume is already at 0%.", true) }
            if action == .volumeUp, after.level >= 0.995 { return ("Volume is already at 100%.", true) }
            return ("The volume stayed at \(now)%. The key did not reach the system, or the output device ignores volume keys.", false)
        }
    }
}
