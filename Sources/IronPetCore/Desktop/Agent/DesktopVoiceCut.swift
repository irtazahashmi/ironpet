import Foundation

/// Decides when the spoken reply goes quiet because the user started to speak. The first voice activity in the echo-cancelled mic
/// signal pauses the reply at once. If words follow, the app stops the reply for good (`confirmed`). If none follow, the reply
/// resumes after `hold` seconds without sound. The echo guard still decides what becomes a request, not when to go quiet.
/// The rules live in `VoiceBargeIn`, shared with voice mode.
package struct DesktopVoiceCut {
    package enum Action: Equatable { case none, pause, resume }

    /// Seconds without sound before a paused reply resumes.
    package static let hold = VoiceBargeIn.hold
    /// A chunk louder than this is voice activity, the same level `DesktopSpeechLevel` calls loud.
    package static let threshold = VoiceBargeIn.threshold
    /// Pauses with no words after them before the cut stops pausing for this reply. The speakers' own sound reached the microphone,
    /// so pausing again would only chop the reply.
    package static let selfPauseLimit = VoiceBargeIn.selfPauseLimit

    private var policy = VoiceBargeIn(stopOn: .firstWord)

    package var paused: Bool { policy.paused }
    package var pauses: Int { policy.pauses }
    package var disabled: Bool { policy.disabled }

    package init() {}

    /// One chunk of the mic signal. `voicePlaying` is whether a reply is being played.
    package mutating func feed(rms: Float, seconds: Double, voicePlaying: Bool) -> Action {
        switch policy.sound(rms: rms, seconds: seconds, playing: voicePlaying) {
        case .pause: return .pause
        case .resume: return .resume
        default: return .none
        }
    }

    /// Real words followed: the reply is stopped for good.
    package mutating func confirmed() { policy.confirmed() }

    /// A new reply starts, so the count of pauses starts again.
    package mutating func newReply() { policy.newReply() }
}
