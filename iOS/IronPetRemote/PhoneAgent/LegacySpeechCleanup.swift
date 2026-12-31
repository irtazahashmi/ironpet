import Foundation

/// Removes what the phone's own speech left behind: the downloaded models, the learned voices and their Keychain key, and the choices
/// of the voice settings. The server does the speech now. It runs once.
enum LegacySpeechCleanup {
    /// The Keychain service of the key that encrypted the phone's voices (`VoiceKeychain`, now gone).
    static let keychainService = "dev.ironpet.remote.voiceprints"
    /// Folders under Application Support: FluidAudio's models (Parakeet, Kokoro, speaker labels, Supertonic) and the two Whisper stores.
    static let folders = ["FluidAudio/Models", "IronPet/WhisperKit", "IronPet/WhisperKit-large-v3"]
    /// Files and folders next to the phone's database: the encrypted voices and the transcription work folder.
    static let files = ["standalone-voices.enc", "standalone-meeting-work"]
    /// The choices of Settings, Voice, and of the meeting processing row.
    static let defaultsKeys = ["standalone.voice", "meetings.processing"]
    /// Set once the cleanup ran, so the next launch skips it.
    static let doneKey = "legacySpeech.removed"

    /// Runs the cleanup unless it ran before. `removeService` deletes every Keychain item of one service.
    static func run(support: URL = StandaloneAgentModel.defaultDirectory, defaults: UserDefaults = .standard,
                    removeService: (String) -> Void = LegacyAgentCleanup.removeKeychainService) {
        guard !defaults.bool(forKey: doneKey) else { return }
        for path in folders + files { try? FileManager.default.removeItem(at: support.appendingPathComponent(path)) }
        removeService(keychainService)
        for key in defaultsKeys { defaults.removeObject(forKey: key) }
        defaults.set(true, forKey: doneKey)
    }
}
