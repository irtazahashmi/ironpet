import Foundation
import IronPetKit

/// What to do with a spoken reply when the user talks over it. One pure policy for voice mode and for the desktop helper.
///
/// - Sound while the reply plays pauses it, and the pause ends after `hold` seconds without sound and without words.
/// - With `.firstWord` (the helper), the first real word that is not the reply's echo stops it for good. A single word that also
///   appears in what was just said waits for one more partial, because it is probably the echo.
/// - A stop or wait word stops it at once.
/// - With `.gatedSentence` (voice mode), partial words never stop it. The voice gate's verdict on the finished sentence does.
/// - After a stop for good, the final words are the next command.
package struct VoiceBargeIn {
    package enum StopOn: Equatable {
        case firstWord
        case gatedSentence
    }

    package enum StopReason: Equatable {
        /// Real words that are not the echo.
        case words
        /// "stop" or "wait", before the words are weighed.
        case stopWord
    }

    package enum Action: Equatable {
        case none
        case pause
        case resume
        case stop(StopReason)
        /// The words that follow a stop for good are the next request.
        case command(String)
    }

    /// Seconds without sound before a paused reply resumes.
    package static let hold = 0.6
    /// A chunk louder than this is voice activity.
    package static let threshold: Float = 0.015
    /// Pauses with no words after them before the policy stops pausing for this reply. It still listens for words.
    package static let selfPauseLimit = 3

    package let stopOn: StopOn
    package private(set) var paused = false
    package private(set) var pauses = 0
    package private(set) var disabled = false
    package private(set) var stopped = false
    private var quietFor = 0.0
    private var waitedForEcho = false

    package init(stopOn: StopOn = .firstWord) { self.stopOn = stopOn }

    /// One chunk of the mic signal. `playing` is whether a reply is being played.
    package mutating func sound(rms: Float, seconds: Double, playing: Bool) -> Action {
        let loud = rms > Self.threshold
        if paused {
            guard playing else { paused = false; quietFor = 0; return .none }
            if loud { quietFor = 0; return .none }
            quietFor += seconds
            if quietFor >= Self.hold { paused = false; quietFor = 0; return .resume }
            return .none
        }
        guard playing, loud, !disabled, !stopped else { return .none }
        pauses += 1
        if pauses > Self.selfPauseLimit { disabled = true; return .none }
        paused = true
        quietFor = 0
        return .pause
    }

    /// A partial transcript. `residual` is what is left of it after the reply's own words are taken out, `echoLikely` is whether it
    /// is a single word that the reply just said.
    package mutating func partial(residual: String, echoLikely: Bool, playing: Bool) -> Action {
        guard stopOn == .firstWord, playing || paused, !stopped else { return .none }
        switch DesktopInterrupt.classify(residual) {
        case .stop, .wait: return stopForGood(.stopWord)
        default: break
        }
        guard TranscriptCleanup.hasWords(residual) else { return .none }
        if echoLikely, !waitedForEcho {
            waitedForEcho = true
            return .none
        }
        return stopForGood(.words)
    }

    /// The finished sentence. After a stop for good it is the next command. In voice mode the gate decides: a request stops the reply
    /// and a noise lets it go on.
    package mutating func final(_ text: String, gateStops: Bool = false) -> Action {
        if stopped { return TranscriptCleanup.hasWords(text) ? .command(text) : .none }
        if stopOn == .gatedSentence, gateStops { return stopForGood(.words) }
        return .none
    }

    private mutating func stopForGood(_ reason: StopReason) -> Action {
        stopped = true
        paused = false
        quietFor = 0
        return .stop(reason)
    }

    /// The reply was stopped by something else (a new request): the state starts again.
    package mutating func confirmed() { self = VoiceBargeIn(stopOn: stopOn) }

    /// A new reply starts, so the count of pauses starts again.
    package mutating func newReply() { self = VoiceBargeIn(stopOn: stopOn) }

    /// Whether voice mode may hold the reading for a sound: not while a hold is on, and not after `selfPauseLimit` holds for nothing.
    package static func mayHold(pauses: Int, holding: Bool) -> Bool { !holding && pauses < selfPauseLimit }

    /// Voice mode: the voice gate's verdict on a held clip decides between stopping and letting the reading go on.
    package static func gatedStops(verdictStopsReply: Bool) -> Bool { verdictStopsReply }
}
