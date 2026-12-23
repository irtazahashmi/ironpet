import ActivityKit
import AppIntents
import Foundation

/// What a room recording is doing, as the Live Activity shows it.
enum MeetingPhase: String, Codable, Hashable {
    case recording, interrupted, saving, queued, transcribingOnPhone, sentToMac, saved, failed

    var title: LocalizedStringResource {
        switch self {
        case .recording: "Recording the room"
        case .interrupted: "Recording interrupted"
        case .saving: "Saving the recording"
        case .queued: "Recording queued"
        case .transcribingOnPhone: "Transcribing on your iPhone"
        case .sentToMac: "Sent to your Mac"
        case .saved: "Meeting saved"
        case .failed: "Recording not saved"
        }
    }

    /// The SF Symbol the Live Activity draws for this phase. Only `.recording` has the record circle.
    var symbol: String {
        switch self {
        case .recording: "record.circle"
        case .interrupted: "pause.circle"
        case .saving, .transcribingOnPhone: "waveform"
        case .queued: "clock"
        case .sentToMac: "arrow.up.circle"
        case .saved: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    /// How the widget colors the symbol. The widget maps it to a `Color`, because this file is free of SwiftUI.
    enum Tone: Equatable { case recording, working, done, problem }

    var tone: Tone {
        switch self {
        case .recording: .recording
        case .interrupted, .failed: .problem
        case .saved: .done
        case .saving, .queued, .transcribingOnPhone, .sentToMac: .working
        }
    }
}

/// The Live Activity of a room recording: a running timer and a Stop control. Shared with the widget extension, which draws it.
struct MeetingRecordingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, LevelledContent {
        var phase: MeetingPhase
        /// How loud the room is while `phase` is `.recording`, 0 to `MeetingActivityMapping.levelSteps`. Zero in every other phase.
        var level = 0
        /// Why the microphone stopped while `phase` is `.interrupted`.
        var detail: String?

        init(phase: MeetingPhase, level: Int = 0, detail: String? = nil) {
            self.phase = phase
            self.level = level
            self.detail = detail
        }

        /// False once Stop was pressed or the microphone stopped, so the Stop button goes away.
        var recording: Bool { phase == .recording }
    }

    /// The timer counts from here, so the system keeps it running while the app sleeps in the background.
    var startedAt: Date
}

extension Notification.Name {
    /// Posted by `StopMeetingRecordingIntent`. The recorder in the app listens for it.
    static let stopMeetingRecording = Notification.Name("dev.ironpet.stopMeetingRecording")
}

/// The Stop button of the Live Activity. The system runs a `LiveActivityIntent` in the app's process, so the app that holds the recorder
/// hears the notification.
struct StopMeetingRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop recording"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .stopMeetingRecording, object: nil)
        return .result()
    }
}
