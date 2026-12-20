import Foundation

/// The one button inside the composer field. Kept apart from the view so the guards can be tested.
public enum ComposerAction: Equatable, Sendable {
    case stop, send, startVoiceMode, endVoiceMode, stopAndEndVoiceMode, voiceModeBusy, sendDisabled

    /// `canSend` already excludes a send in progress and whitespace-only text. `voiceIdle` is false while a recording or upload runs.
    public static func current(canSend: Bool, running: Bool, voiceAvailable: Bool, voiceModeOn: Bool, voiceIdle: Bool) -> ComposerAction {
        if canSend { return .send }
        // A spoken message starts a turn, so voice mode and a running turn overlap. Both stay reachable, as with the two buttons before.
        if voiceAvailable, voiceModeOn { return running ? .stopAndEndVoiceMode : .endVoiceMode }
        if running { return .stop }
        guard voiceAvailable else { return .sendDisabled }
        return voiceIdle ? .startVoiceMode : .voiceModeBusy
    }
}

/// The defaults key of the retired voice button mode. Both apps remove it at launch.
public enum LegacyVoiceButton {
    public static let defaultsKey = "voiceButtonMode"
}
