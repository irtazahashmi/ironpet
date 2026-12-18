import Foundation
import IronPetKit

/// Why desktop mode turned off. The user's own off (the shortcut, Esc twice, the x, the voice shortcut) has no notice. Every other
/// reason shows a short card by the pet, says it, and writes one log line, so a mode that ended is never a mystery.
package enum DesktopModeOffReason: Equatable {
    case shortcut
    case escTwice
    case closeButton
    /// The user pressed the voice shortcut, so voice mode holds the microphone.
    case voiceModeStarted
    case mainAgent
    /// Bundle ids of the apps holding the microphone.
    case call(apps: [String])
    case meeting
    case lockedScreen
    /// Voice mode started without the user's shortcut (the wake phrase, a toggle), and took the microphone.
    case voiceModeTookMicrophone
    case settings
    case recordingCancelled
    case micFailed(String)
    case micStalled
    case liveUnavailable

    /// The call reason for the apps `CallApps` found, named by `AudioApps`.
    package static func call(bundleIDs: [String]) -> DesktopModeOffReason { .call(apps: bundleIDs.sorted()) }

    /// A short name for the log, without words or app names.
    package var tag: String {
        switch self {
        case .shortcut: return "shortcut"
        case .escTwice: return "esc-twice"
        case .closeButton: return "close-button"
        case .voiceModeStarted: return "voice-shortcut"
        case .mainAgent: return "main-agent"
        case .call: return "call"
        case .meeting: return "meeting"
        case .lockedScreen: return "locked-screen"
        case .voiceModeTookMicrophone: return "voice-mode"
        case .settings: return "settings"
        case .recordingCancelled: return "recording-cancelled"
        case .micFailed: return "mic-failed"
        case .micStalled: return "mic-stalled"
        case .liveUnavailable: return "live-unavailable"
        }
    }

    /// Whether the notice is shown. The user caused the first four.
    package var notifies: Bool {
        switch self {
        case .shortcut, .escTwice, .closeButton, .voiceModeStarted: return false
        default: return true
        }
    }

    /// What the card says and the helper says aloud. It names the cause.
    package var text: String {
        switch self {
        case .shortcut: return "Desktop mode is off."
        case .escTwice: return "Desktop mode is off."
        case .closeButton: return "Desktop mode is off."
        case .voiceModeStarted: return "Desktop mode is off. Voice mode took the microphone."
        case .mainAgent: return "The main assistant closed the helper, so desktop mode is off."
        case .call(let apps):
            let names = apps.map { AudioApps.displayName(forBundleID: $0) }
            switch names.count {
            case 0: return "A call is using the microphone, so desktop mode turned off."
            case 1: return "\(names[0]) is using the microphone, so desktop mode turned off."
            case 2: return "\(names[0]) and \(names[1]) are using the microphone, so desktop mode turned off."
            default: return "\(names[0]), \(names[1]) and \(names.count - 2) more apps are using the microphone, so desktop mode turned off."
            }
        case .meeting: return "A meeting is being recorded, so desktop mode turned off."
        case .lockedScreen: return "The screen is locked, so desktop mode turned off."
        case .voiceModeTookMicrophone: return "Voice mode took the microphone, so desktop mode turned off."
        case .settings: return "A change in Settings turned desktop mode off."
        case .recordingCancelled: return "The recording was cancelled, so desktop mode turned off."
        case .micFailed: return "The microphone stopped working, so desktop mode turned off."
        case .micStalled: return "The microphone stopped delivering sound, so desktop mode turned off."
        case .liveUnavailable: return "Live transcription is not available, so desktop mode turned off."
        }
    }

    /// The part of the log line after the tag: the app names of a call or the failure message. Never heard words.
    package var detail: String {
        switch self {
        case .call(let apps): return apps.map { AudioApps.displayName(forBundleID: $0) }.joined(separator: ", ")
        case .micFailed(let message): return message
        default: return ""
        }
    }

    /// "Desktop mode off: <tag> (<detail>)". `detail` replaces the reason's own detail when given.
    package func logLine(detail override: String = "") -> String {
        let text = override.isEmpty ? detail : override
        return text.isEmpty ? "Desktop mode off: \(tag)" : "Desktop mode off: \(tag) (\(text))"
    }
}

/// What the app saw that may turn desktop mode off.
package enum DesktopQuiet: Equatable {
    case call(apps: [String])
    case meeting
    case lockedScreen
    case voiceMode
}

/// Decides from the mode watch's polls whether the mode turns off. A call counts only after the app has held the microphone for
/// `callHold` seconds in a row, because a browser tab or a dictation helper holds the input for one poll now and then. A meeting
/// recording, a locked screen and voice mode act on the first poll.
package struct DesktopQuietWatch {
    package static let callHold: TimeInterval = 4

    private var callSince: Date?

    package init() {}

    package mutating func reset() { callSince = nil }

    package mutating func feed(_ quiet: DesktopQuiet?, at now: Date) -> DesktopModeOffReason? {
        guard let quiet else {
            callSince = nil
            return nil
        }
        switch quiet {
        case .call(let apps):
            if callSince == nil { callSince = now }
            guard now.timeIntervalSince(callSince!) >= Self.callHold else { return nil }
            return .call(bundleIDs: apps)
        case .meeting:
            callSince = nil
            return .meeting
        case .lockedScreen:
            callSince = nil
            return .lockedScreen
        case .voiceMode:
            callSince = nil
            return .voiceModeTookMicrophone
        }
    }
}

/// Which reasons may turn desktop mode off. The user's own (the shortcut, Esc twice, the x, the main agent, the voice shortcut,
/// Settings) may, and so may what makes listening impossible (a call, a meeting recording, a locked screen, voice mode taking the
/// microphone, a failed or stalled microphone, no live transcription). A dropped recording may not: it ends the session and the mode
/// listens again. A task's end (done, a fast-path end, a check, a stall, the money limit, a single Esc) is a `DesktopTask` ending and
/// has no `DesktopModeOffReason` at all.
package enum DesktopModeOffPolicy {
    package static func allows(_ reason: DesktopModeOffReason) -> Bool {
        switch reason {
        case .recordingCancelled: return false
        default: return true
        }
    }
}

/// Whether desktop mode opens its microphone again after an end, and the wait for an agent that is still finishing. The first check
/// once gave up when the part AB end check still ran 0.7 s after the end, which left the mode on and deaf.
package enum DesktopListenAgain {
    package enum Next: Equatable {
        case startNow
        case waitForIdle
        case nothing
    }

    package static func next(modeOn: Bool, sessionOpen: Bool, followUpOpen: Bool, running: Bool) -> Next {
        guard modeOn, !sessionOpen, !followUpOpen else { return .nothing }
        return running ? .waitForIdle : .startNow
    }

    /// Waits `settle` seconds, then asks `state` every `step` seconds while it says `.waitForIdle`, for at most `limit` seconds in all.
    /// True when the microphone should open now. False when the mode turned off, another listener opened or the limit passed.
    @MainActor
    package static func resolve(settle: TimeInterval, step: TimeInterval, limit: TimeInterval,
                                state: () -> Next, sleep: (TimeInterval) async -> Void) async -> Bool {
        var waited = 0.0
        if settle > 0 {
            await sleep(settle)
            waited += settle
        }
        while true {
            switch state() {
            case .startNow: return true
            case .nothing: return false
            case .waitForIdle:
                guard waited + step <= limit else { return false }
                await sleep(step)
                waited += step
            }
        }
    }
}
