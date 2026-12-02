import AppKit
import CoreGraphics
import IronPetCore

/// The Mac side of "Hey <pet name>": it gives `WakeWordListener` a plain microphone, the on-device speech model, and the checks
/// for a call, a meeting recording and a locked screen, and starts a spoken conversation in the primary chat when the phrase is
/// heard. The conversation is the one the shortcut starts, except that it ends by itself after `voiceMode.silenceSeconds`
/// with nothing said, plays a short sound, and goes back to waiting.
@MainActor
final class WakeWordController {
    /// Settings reads its status from here.
    static let shared = WakeWordController()

    let listener = WakeWordListener()

    /// Called when a conversation ended for lack of speech, to show the pet is waiting again.
    var onBackToWaiting: () -> Void = {}
    /// The sound that marks it. Tests replace it.
    var playEndSound: () -> Void = { NSSound(named: "Tink")?.play() }

    private weak var spoken: SpokenMessageController?

    private init() {}

    /// Connects the listener to the spoken conversation. `quietReason` is the one the conversation uses for calls and meetings.
    func attach(to spoken: SpokenMessageController, quietReason: @escaping () -> String?) {
        self.spoken = spoken
        listener.petName = { ConfigStore.shared.config.pet.name }
        listener.microphoneAllowed = { await VoiceController.microphoneAllowed() }
        listener.makeMic = { ConversationMic(voiceProcessing: false) }
        listener.quietReason = { Self.screenLocked() ? "a locked screen" : quietReason() }
        listener.unavailableReason = { Self.speechModelProblem() }
        listener.conversationActive = { [weak spoken] in spoken?.recorder.isActive ?? false }
        listener.transcribe = { wav in
            let engine = try OnDeviceSpeech.shared.requireEngine()
            let segments = try await engine.transcribe(samples: WAV.floatSamples(of: wav))
            return segments.map(\.text).joined(separator: " ")
        }
        listener.onWake = { [weak self] rest in self?.woke(rest: rest) }
        spoken.conversationStarted = { [weak self] in self?.listener.conversationStarted() }
        spoken.conversationEnded = { [weak self] in self?.listener.conversationEnded() }
        spoken.conversationFailedToStart = { [weak self] in self?.listener.conversationEnded() }
        spoken.recorder.onIdle = { [weak self] in
            self?.playEndSound()
            self?.onBackToWaiting()
        }
    }

    /// Follows `Config.voiceMode.wakeWord`. Voice notes must be on too, since the conversation sends and transcribes through them.
    func apply(_ config: Config) {
        listener.setEnabled(config.voiceMode.wakeWord && config.voice.enabled)
    }

    private func woke(rest: String) {
        guard let spoken else { return }
        // This conversation ends on its own; one started with the shortcut does not.
        spoken.recorder.idleLimit = TimeInterval(ConfigStore.shared.config.voiceMode.silenceSeconds)
        spoken.recorder.start(withMessage: rest)
    }

    /// The on-device model is the only recognizer that runs before the phrase, so a Mac without it cannot listen.
    private static func speechModelProblem() -> String? {
        guard OnDeviceVoiceModels.isSupported else { return OnDeviceVoiceModels.unsupportedMessage }
        guard OnDeviceSpeech.shared.engine != nil else {
            return "Listening for the wake phrase needs the on-device speech model. Download it above."
        }
        return nil
    }

    static func screenLocked() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
}
