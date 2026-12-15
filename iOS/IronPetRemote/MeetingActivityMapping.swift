import Foundation

/// What a room recording knows that its Live Activity shows. `MeetingActivityMapping` is the one place that turns it into content.
struct MeetingActivitySnapshot: Equatable {
    enum Stage: Equatable { case recording, saving, queued, transcribingOnPhone, sentToMac, saved, failed }

    var stage = Stage.recording
    /// Why the microphone stopped. Nil while it records.
    var interruption: String?
    /// Why the Mac refused the recording. Set with the `.failed` stage.
    var failure: String?
    /// Loudness of the room, 0...1.
    var level: Float = 0
}

enum MeetingActivityMapping {
    /// The meter has this many steps, as in voice mode.
    static let levelSteps = VoiceActivityMapping.levelSteps

    static func content(_ s: MeetingActivitySnapshot) -> MeetingRecordingAttributes.ContentState {
        typealias Content = MeetingRecordingAttributes.ContentState
        switch s.stage {
        case .recording:
            if let reason = s.interruption { return Content(phase: .interrupted, detail: reason) }
            return Content(phase: .recording, level: VoiceActivityMapping.step(s.level))
        case .saving: return Content(phase: .saving)
        case .queued: return Content(phase: .queued)
        case .transcribingOnPhone: return Content(phase: .transcribingOnPhone)
        case .sentToMac: return Content(phase: .sentToMac)
        case .saved: return Content(phase: .saved)
        case .failed: return Content(phase: .failed, detail: s.failure)
        }
    }
}
