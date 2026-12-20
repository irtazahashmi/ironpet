import Foundation
import IronPetKit

/// The helper's voice, as the barge-in needs it.
@MainActor
package protocol DesktopBargePlayer: AnyObject {
    var isPlaying: Bool { get }
    func pause()
    func resume()
    /// Stops for good and drops what is queued.
    func stop()
}

/// The chat's read-aloud of a handover reply, as the barge-in needs it. The stop goes through the chat's own owner call.
@MainActor
package protocol DesktopBargeChat: AnyObject {
    var isPlaying: Bool { get }
    func pause()
    func resume()
    /// His words arrived: the chat cuts the message it reads for good (`ChatVoiceSharing.userWordsHeard`).
    func userWordsHeard()
}

/// Joins the live session's partials and the microphone's loudness to `VoiceBargeIn`, and acts on its verdict: sound pauses the
/// reply, his first real word stops it for good through its owners, a stop word stops it at once. The words themselves go on as the
/// next request through the live session.
@MainActor
package final class DesktopBargeInDriver {
    private let player: any DesktopBargePlayer
    private let chat: any DesktopBargeChat
    private let now: () -> Date
    private let log: (String) -> Void
    package private(set) var policy = VoiceBargeIn(stopOn: .firstWord)
    private var firstWord: Date?
    private var lastTiming: DesktopBargeInTiming?
    /// After a stop for good: the voice went quiet, so the next time it plays is a new reply.
    private var quietSinceStop = false

    package init(player: any DesktopBargePlayer, chat: any DesktopBargeChat, now: @escaping () -> Date = { Date() }, log: @escaping (String) -> Void = { _ in }) {
        self.player = player
        self.chat = chat
        self.now = now
        self.log = log
    }

    package var timing: DesktopBargeInTiming? { lastTiming }
    private var playing: Bool { player.isPlaying || chat.isPlaying }

    /// A reply that plays after a stop for good is a new one: the policy starts again.
    private func watchForNewReply() {
        guard policy.stopped else { return }
        if !playing { quietSinceStop = true } else if quietSinceStop { newReply() }
    }

    /// One chunk of the mic signal.
    package func sound(rms: Float, seconds: Double) {
        watchForNewReply()
        let wasDisabled = policy.disabled
        switch policy.sound(rms: rms, seconds: seconds, playing: playing) {
        case .pause: player.pause(); chat.pause()
        case .resume: player.resume(); chat.resume()
        default: break
        }
        if policy.disabled, !wasDisabled {
            log("Voice cut gave up pausing for this reply: it paused itself \(VoiceBargeIn.selfPauseLimit) times with no words after it, so its own sound reaches the microphone. It still stops on real words.")
            player.resume()
            chat.resume()
        }
    }

    /// A partial transcript with the voice's own words taken out.
    package func partial(_ text: String, echoLikely: Bool, chunkStart: Date, decodeEnd: Date) {
        if firstWord == nil, TranscriptCleanup.hasWords(text) { firstWord = chunkStart }
        let verdict = policy.partial(residual: text, echoLikely: echoLikely, playing: playing)
        guard case .stop(let reason) = verdict else { return }
        let checked = now()
        player.stop()
        chat.userWordsHeard()
        quietSinceStop = false
        let done = now()
        let timing = DesktopBargeInTiming(firstWord: firstWord ?? chunkStart, decodeEnded: decodeEnd, echoChecked: checked, stopped: done)
        lastTiming = timing
        log(reason == .stopWord ? timing.logLine + ", stop word" : timing.logLine)
    }

    /// The finished sentence. Returns the next request when a stop for good came first.
    package func final(_ text: String) -> String? {
        if case .command(let words) = policy.final(text) { return words }
        return nil
    }

    /// The spoken reply ended or a new one starts.
    package func newReply() {
        policy.newReply()
        quietSinceStop = false
        firstWord = nil
    }

    /// The reply was stopped by something else, so the state starts again.
    package func confirmed() {
        policy.confirmed()
        firstWord = nil
    }
}
