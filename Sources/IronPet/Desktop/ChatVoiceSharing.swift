import Foundation

/// The chat's own voice as the desktop agent sees it: it reads the answer of a handed-over request.
struct ChatVoiceLink {
    var isSpeaking: () -> Bool = { false }
    var isPlaying: () -> Bool = { false }
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    /// Stops the message being read, and only while the chat speaks.
    var cutMessage: () -> Void = {}
    /// Whether the chat can read an answer at all, so the microphone filters its sound.
    var canSpeak: () -> Bool = { false }
}

/// Who may talk when: the chat's answer waits while the user speaks, the desktop agent's own voice plays or its question waits, and a
/// clip that plays when a question comes up is paused until it is answered. Nothing is dropped, only delayed.
@MainActor
final class ChatVoiceSharing {
    var link = ChatVoiceLink()
    /// Words are being said right now.
    var userSpeaking: () -> Bool = { false }
    /// What the live session has heard of a sentence that is not finished. It can be left over (a sound taken for speech), so it counts
    /// only while it changes or speech is heard.
    var liveTranscript: () -> String = { "" }
    var now: () -> Date = { Date() }
    /// How long an unchanged transcript with no speech counts as someone talking.
    var staleAfter: TimeInterval = 10
    private var seenTranscript = ""
    private var changedAt = Date.distantPast
    var ownVoiceSpeaking: () -> Bool = { false }
    var questionWaiting: () -> Bool = { false }
    private var pausedForQuestion = false

    /// A queued piece of the answer waits while this is true.
    /// The hold of a question and of the agent's own voice ends by itself (the answer timeout, the end of the clip), and so does speech.
    var holds: Bool {
        let speaking = userSpeaking()
        let text = liveTranscript()
        let moment = now()
        if text != seenTranscript || speaking { seenTranscript = text; changedAt = moment }
        let stale = moment.timeIntervalSince(changedAt) >= staleAfter
        return speaking || (!text.isEmpty && !stale) || ownVoiceSpeaking() || questionWaiting()
    }

    func questionAsked() {
        guard link.isPlaying() else { return }
        link.pause()
        pausedForQuestion = true
    }

    func questionResolved() {
        guard pausedForQuestion else { return }
        pausedForQuestion = false
        link.resume()
    }

    /// The user's voice paused the clip, or let it go on. A question that waits keeps it paused.
    func voiceCutPaused() { link.pause() }
    func voiceCutResumed() { if !pausedForQuestion { link.resume() } }

    /// Words of the user arrived. When they are not the app's own voice and the chat reads a message, that message stops for good.
    /// Never when the chat is not speaking, since any stop of the shared speaker silences the rest of a running turn.
    /// Returns whether the message was cut.
    @discardableResult
    func userWordsHeard(isEcho: Bool) -> Bool {
        guard !isEcho, link.isSpeaking() else { return false }
        link.cutMessage()
        return true
    }
}
