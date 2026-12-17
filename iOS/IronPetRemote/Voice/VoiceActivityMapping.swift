import Foundation

/// What the voice model knows that the Live Activity shows. `VoiceActivityMapping` is the one place that turns it into content, so
/// code that changes voice state (the interruptions in #933, for example) never touches the Live Activity.
struct VoiceActivitySnapshot: Equatable {
    var voiceModeOn = false
    /// The mic records.
    var recording = false
    /// The mic recording holds speech, not only silence or the reply's echo.
    var hearing = false
    /// The recording ended and the Mac turns it into text.
    var transcribing = false
    /// The Mac does not answer and the phone tries again.
    var connecting = false
    /// A reply plays or arrives.
    var speaking = false
    /// The message is sent and no reply has started.
    var waitingForReply = false
    /// The call is muted from the system or AirPods.
    var muted = false
    /// Loudness of the input, 0...1.
    var level: Float = 0
    var replyText: String?
    /// Why voice mode ended. Nil for a stop the user asked for.
    var reason: String?
}

enum VoiceActivityMapping {
    /// The meter has this many steps, so a level update that changes nothing the eye sees is not sent.
    static let levelSteps = 5
    /// The reply preview is cut to this many characters.
    static let previewLimit = 60

    static func content(_ s: VoiceActivitySnapshot) -> VoiceListeningAttributes.ContentState {
        typealias Content = VoiceListeningAttributes.ContentState
        guard s.voiceModeOn else {
            guard let reason = s.reason, !reason.isEmpty else { return Content(phase: .stopped) }
            return Content(phase: .failed, detail: reason)
        }
        if s.muted { return Content(phase: .muted) }
        if s.connecting { return Content(phase: .connecting) }
        // The user speaks over a reply: the mic has the floor.
        if s.recording, s.hearing { return Content(phase: .hearing, level: step(s.level)) }
        if s.speaking { return Content(phase: .replying, detail: preview(s.replyText)) }
        if s.transcribing { return Content(phase: .sending) }
        if s.waitingForReply { return Content(phase: .waiting) }
        return Content(phase: .listening)
    }

    static func step(_ level: Float) -> Int {
        max(0, min(levelSteps, Int((level * Float(levelSteps)).rounded())))
    }

    /// The first words of the reply on one line, or nil when it has no text yet.
    static func preview(_ text: String?) -> String? {
        let line = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count <= previewLimit ? line : String(line.prefix(previewLimit - 1)) + "…"
    }
}
