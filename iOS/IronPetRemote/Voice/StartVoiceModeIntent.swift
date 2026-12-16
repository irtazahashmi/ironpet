import AppIntents
import Foundation

/// The Action button and lock screen entry to voice mode. `AudioRecordingIntent` lets the system run it in the app's process in the
/// background, with the microphone, without unlocking the phone. `LiveActivityIntent` is what lets it start the Live Activity from the
/// background, which `Activity.request` refuses otherwise (`ActivityAuthorizationError.visibility`, #1021). Needs iOS 18; on iOS 17 the shortcut is not offered.
@available(iOS 18.0, *)
struct StartVoiceModeIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Start voice mode"
    // App Store Connect rejects intent metadata that names an Apple product (ITMS-90626), so no "Mac" or "iPhone" here.
    static let description = IntentDescription("Starts listening. IronPet sends what you say to your pet's chat and reads the summary of the reply aloud.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        if let failure = await VoiceLaunch.shared.toggle(requireActivity: true) { throw failure }
        return .result()
    }
}

/// Lists the intent in Shortcuts and in the Action button's shortcut picker.
@available(iOS 18.0, *)
struct IronPetShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartVoiceModeIntent(),
                    phrases: ["Start voice mode in \(.applicationName)", "Talk to \(.applicationName)"],
                    shortTitle: "Voice mode", systemImageName: "waveform")
        AppShortcut(intent: ToggleRoomRecordingIntent(),
                    phrases: ["Start recording in \(.applicationName)", "Record the room with \(.applicationName)"],
                    shortTitle: "Start recording", systemImageName: "record.circle")
    }
}
