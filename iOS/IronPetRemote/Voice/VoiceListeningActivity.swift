import ActivityKit
import AppIntents
import Foundation
import os

/// The Live Activity of voice mode started from the Action button or Shortcuts. The system stops a recording that an
/// `AudioRecordingIntent` starts unless a Live Activity shows it. Shared with the widget extension, which draws it.
struct VoiceListeningAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// False once Stop was pressed and the activity is closing.
        var listening: Bool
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
    /// Shows the activity. False when the system refused it, which the caller logs.
    @discardableResult func start() -> Bool
    func end()
}

@MainActor
final class VoiceListeningActivity: VoiceActivityControlling {
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-launch")
    private var activity: Activity<VoiceListeningAttributes>?

    func start() -> Bool {
        guard activity == nil else { return true }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            Self.logger.error("Live Activities are off for IronPet, so the system may stop the recording")
            return false
        }
        let content = ActivityContent(state: VoiceListeningAttributes.ContentState(listening: true), staleDate: nil)
        do {
            activity = try Activity.request(attributes: VoiceListeningAttributes(startedAt: Date()), content: content)
            return true
        } catch {
            Self.logger.error("the Live Activity was refused: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func end() {
        let ending = activity
        activity = nil
        Task { await ending?.end(ActivityContent(state: .init(listening: false), staleDate: nil), dismissalPolicy: .immediate) }
    }
}
