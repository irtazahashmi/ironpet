import ActivityKit
import AppIntents
import Foundation
import os

/// What voice mode is doing, as the Live Activity shows it.
enum VoicePhase: String, Codable, Hashable {
    case listening, hearing, muted, connecting, sending, waiting, replying, stopped, failed

    var title: LocalizedStringResource {
        switch self {
        case .listening: "IronPet is listening"
        case .hearing: "Hearing you"
        case .muted: "Muted"
        case .connecting: "Connecting to your Mac"
        case .sending: "Sending to your Mac"
        case .waiting: "Waiting for the reply"
        case .replying: "Replying"
        case .stopped: "Voice mode stopped"
        case .failed: "Voice mode failed"
        }
    }
}

/// The Live Activity of voice mode started from the Action button or Shortcuts. The system stops a recording that an
/// `AudioRecordingIntent` starts unless a Live Activity shows it. Shared with the widget extension, which draws it.
struct VoiceListeningAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, LevelledContent {
        var phase: VoicePhase
        /// How loud the input is while `phase` is `.hearing`, 0 to `VoiceActivityMapping.levelSteps`. Zero in every other phase.
        var level = 0
        /// The preview of the reply while `.replying`, or the reason while `.failed`. A stop the user asked for has no reason.
        var detail: String?

        init(phase: VoicePhase, level: Int = 0, detail: String? = nil) {
            self.phase = phase
            self.level = level
            self.detail = detail
        }

        /// False once voice mode has ended, so the Stop button goes away.
        var listening: Bool { phase != .stopped && phase != .failed }
    }

    var startedAt: Date
}

extension Notification.Name {
    /// Posted by `StopVoiceModeIntent`. `VoiceLaunch` in the app listens for it.
    static let stopVoiceMode = Notification.Name("dev.ironpet.stopVoiceMode")
}

/// The Stop button of the Live Activity. The system runs a `LiveActivityIntent` in the app's process.
struct StopVoiceModeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop listening"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .stopVoiceMode, object: nil)
        return .result()
    }
}

/// Starts and ends the Live Activity of voice mode. Tests pass a fake, because Live Activities do not run in the simulator tests.
@MainActor
protocol VoiceActivityControlling: AnyObject {
    /// Shows the activity and says how the request ended. The implementation logs a refusal.
    @discardableResult func start() -> LiveActivityStart
    func update(_ content: VoiceListeningAttributes.ContentState)
    /// Ends the activity with a last content. One that has a reason stays on the lock screen for a while.
    func end(_ content: VoiceListeningAttributes.ContentState)
}

extension VoiceActivityControlling {
    func end() { end(.init(phase: .stopped)) }
}

@MainActor
final class VoiceListeningActivity: VoiceActivityControlling {
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-launch")
    private var activity: Activity<VoiceListeningAttributes>?

    private let enabled: () -> Bool
    private let request: ActivityRequest<VoiceListeningAttributes>

    init(enabled: @escaping () -> Bool = { ActivityAuthorizationInfo().areActivitiesEnabled },
         request: @escaping ActivityRequest<VoiceListeningAttributes> = LiveActivityRequest.system()) {
        self.enabled = enabled
        self.request = request
    }

    func start() -> LiveActivityStart {
        // One the system or the person ended does not count as showing.
        if let activity, activity.activityState == .active { return .shown }
        let content = ActivityContent(state: VoiceListeningAttributes.ContentState(phase: .listening), staleDate: nil)
        return LiveActivityRequest.run(attributes: VoiceListeningAttributes(startedAt: Date()), content: content, enabled: enabled,
                                       request: request, logger: Self.logger) { activity = $0 }
    }

    func update(_ content: VoiceListeningAttributes.ContentState) {
        guard let activity else { return }
        Task { await activity.update(ActivityContent(state: content, staleDate: nil)) }
    }

    /// How long a reason stays on the lock screen.
    private static let lingerSeconds: TimeInterval = 8

    func end(_ content: VoiceListeningAttributes.ContentState) {
        let ending = activity
        activity = nil
        Task { await ending?.end(ActivityContent(state: content, staleDate: nil), dismissalPolicy: content.detail == nil ? .immediate : .after(Date().addingTimeInterval(Self.lingerSeconds))) }
    }
}
