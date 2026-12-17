import Foundation

/// Decides when the spoken reply goes quiet because the user started to speak. The first voice activity in the echo-cancelled mic
/// signal pauses the reply at once. If words follow, the app stops the reply for good (`confirmed`). If none follow, the reply
/// resumes after `hold` seconds without sound. The echo guard still decides what becomes a request, not when to go quiet.
package struct DesktopVoiceCut {
    package enum Action: Equatable { case none, pause, resume }

    /// Seconds without sound before a paused reply resumes.
    package static let hold = 0.6
    /// A chunk louder than this is voice activity, the same level `DesktopSpeechLevel` calls loud.
    package static let threshold: Float = 0.015
    /// Pauses with no words after them before the cut stops pausing for this reply. The speakers' own sound reached the microphone,
    /// so pausing again would only chop the reply.
    package static let selfPauseLimit = 3

    package private(set) var paused = false
    package private(set) var pauses = 0
    package private(set) var disabled = false
    private var quietFor = 0.0

    package init() {}

    /// One chunk of the mic signal. `voicePlaying` is whether a reply is being played.
    package mutating func feed(rms: Float, seconds: Double, voicePlaying: Bool) -> Action {
        let loud = rms > Self.threshold
        if paused {
            guard voicePlaying else { paused = false; quietFor = 0; return .none }
            if loud { quietFor = 0; return .none }
            quietFor += seconds
            if quietFor >= Self.hold { paused = false; quietFor = 0; return .resume }
            return .none
        }
        guard voicePlaying, loud, !disabled else { return .none }
        pauses += 1
        if pauses > Self.selfPauseLimit { disabled = true; return .none }
        paused = true
        quietFor = 0
        return .pause
    }

    /// Real words followed: the reply is stopped for good.
    package mutating func confirmed() { self = DesktopVoiceCut() }

    /// A new reply starts, so the count of pauses starts again.
    package mutating func newReply() { self = DesktopVoiceCut() }
}
