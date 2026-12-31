import AppKit
import CoreGraphics
import IronPetCore
import os
import IronPetKit
import IronPetMacServer

/// The Mac side of "Hey <pet name>" and "Hey <companion>": it gives `WakeWordListener` a plain microphone, the on-device speech model, and the checks
/// for a call, a meeting recording and a locked screen, and starts a spoken conversation in the primary chat when the phrase is
/// heard. The conversation is the one the shortcut starts, except that it ends by itself after `voiceMode.silenceSeconds`
/// with nothing said, plays a short sound, and goes back to waiting.
@MainActor
final class WakeWordController {
    /// Settings reads its status from here.
    static let shared = WakeWordController()

    let listener = WakeWordListener()

    /// `log stream --predicate 'subsystem == "ironpet" AND category == "wake-word"'`. What the speech model heard is private, since it
    /// is whatever was said in the room; the match result and the status are public.
    private static let logger = Logger(subsystem: "ironpet", category: "wake-word")

    /// Turns desktop mode on for "Hey <companion>" with what followed as the first request. Returns whether the mode is on afterwards.
    /// The app sets it to the desktop agent's `wake(firstRequest:)`.
    var onDesktopWake: (_ firstRequest: String) -> Bool = { _ in false }
    /// Called when a conversation ended for lack of speech, to show the pet is waiting again.
    var onBackToWaiting: () -> Void = {}
    /// The sound that marks it. Tests replace it.
    var playEndSound: () -> Void = { NSSound(named: "Tink")?.play() }

    private weak var spoken: SpokenMessageController?
    private var voiceNotes: [WeakVoice] = []
    private struct WeakVoice { weak var controller: VoiceController? }
    private var inputWatcher: DefaultInputWatcher?
    private var displayObservers: [NSObjectProtocol] = []
    /// True between `screensDidSleepNotification` and `screensDidWakeNotification`. Core Audio holds a sleep assertion for as long as
    /// the microphone runs, so the microphone closes while the displays sleep and idle system sleep can happen.
    private(set) var displaysAsleep = false

    private init() {}

    /// Connects the listener to the spoken conversation. `quietReason` is the one the conversation uses for calls and meetings.
    func attach(to spoken: SpokenMessageController, quietReason: @escaping () -> String?, desktopModeOn: @escaping () -> Bool = { false }) {
        self.spoken = spoken
        listener.petName = { ConfigStore.shared.config.voiceWakeName }
        listener.desktopName = { ConfigStore.shared.config.desktopWakeName }
        listener.microphoneAllowed = { await VoiceController.microphoneAllowed() }
        listener.makeMic = { Self.makeWakeMic() }
        listener.quietReason = { [weak self] in
            if Self.screenLocked() { return "a locked screen" }
            if self?.displaysAsleep == true { return Self.displayAsleepReason }
            return quietReason()
        }
        watchDisplaySleep()
        listener.unavailableReason = { Self.speechModelProblem() }
        // Desktop mode holds the microphone too, so a Settings toggle of the wake phrase while it is on must not open a second one.
        listener.conversationActive = { [weak spoken, weak self] in
            (spoken?.recorder.isActive ?? false) || desktopModeOn() || self?.voiceNoteUsesMicrophone == true
        }
        listener.transcribe = { wav in
            let engine = try OnDeviceSpeech.shared.requireEngine()
            // Always Parakeet, whatever dictation uses: an always-listening Whisper would hold its memory and compute all day.
            let segments = try await engine.transcribeForWakeWord(samples: WAV.floatSamples(of: wav))
            return segments.map(\.text).joined(separator: " ")
        }
        listener.onHeard = { text, matched in
            Self.logger.notice("heard \"\(text, privacy: .private)\" matched=\(matched, privacy: .public)")
        }
        listener.onDroppedForLength = { seconds, peak, average in
            let line = String(format: "utterance too long, dropped, %.1f s, peak %.0f dB, average %.0f dB", seconds, peak, average)
            Self.logger.notice("\(line, privacy: .public)")
        }
        listener.onStatusChange = { status in
            Self.logger.notice("status \(Self.describe(status), privacy: .public)")
        }
        listener.onWake = { [weak self] target, rest in self?.woke(target, rest: rest) }
        // A mic that gave up never hears another configuration change. A new default input (a headset reconnecting) is the cue to try again.
        inputWatcher = DefaultInputWatcher { [weak self] in
            Task { @MainActor in self?.defaultInputChanged() }
        }
        spoken.recorder.willOpenMic = { [weak self] in self?.listener.conversationStarted() }
        spoken.conversationStarted = { [weak self] in self?.listener.conversationStarted() }
        spoken.conversationEnded = { [weak self] in self?.listener.conversationEnded() }
        spoken.conversationFailedToStart = { [weak self] in self?.listener.conversationEnded() }
        spoken.recorder.onIdle = { [weak self] in
            self?.playEndSound()
            self?.onBackToWaiting()
        }
    }

    /// A voice note or a dictation opens its own microphone. While one is open, or still opening, the listener keeps its own closed,
    /// since a Bluetooth headset that opens two microphones at once can leave the second one without sound for seconds. The listener
    /// opens its microphone again when the last of them lets go.
    func attachVoiceNotes(_ controllers: [VoiceController]) {
        voiceNotes = controllers.map { WeakVoice(controller: $0) }
        for controller in controllers {
            controller.makeMicrophone = { [weak self] () -> AudioSource in
                if let loan = self?.listener.lendMic() { return BorrowedMicSource(loan: loan) }
                return MicrophoneSource()
            }
            controller.willOpenMicrophone = { [weak self] in self?.listener.conversationStarted() }
            controller.didReleaseMicrophone = { [weak self] in
                guard let self, !voiceNoteUsesMicrophone else { return }
                listener.conversationEnded()
            }
        }
    }

    private var voiceNoteUsesMicrophone: Bool { voiceNotes.contains { $0.controller?.isUsingMicrophone == true } }

    /// A fresh microphone starts with a fresh noise floor, so this is where a device change gets its reset. The mic is built
    /// again each time the listener reopens it. Logs the starting levels, and each sound that stayed under the threshold.
    private static func makeWakeMic() -> ConversationMic {
        let tuning = VoiceActivity.Tuning.wakeWord
        let mic = ConversationMic(voiceProcessing: false, tuning: tuning)
        var activity = VoiceActivity(tuning: tuning)
        activity.resetNoiseFloor()
        logger.notice("\(describeThresholds(level: 0, noiseFloor: activity.noiseFloor, startLevel: activity.startLevel), privacy: .public)")
        mic.onNearMiss = { miss in
            let detail = describeThresholds(level: miss.peak, noiseFloor: miss.noiseFloor, startLevel: miss.startLevel)
            if miss.capped {
                logger.notice("loud input, start threshold capped, \(detail, privacy: .public)")
            } else {
                logger.notice("candidate too quiet, \(detail, privacy: .public)")
            }
        }
        return mic
    }

    static let displayAsleepReason = "the screen is asleep"

    /// Follows the displays. Both notifications check the listener at once, so the microphone closes and opens without waiting for
    /// the next quiet check.
    private func watchDisplaySleep() {
        guard displayObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            displayObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setDisplaysAsleep(asleep) }
            })
        }
    }

    func setDisplaysAsleep(_ asleep: Bool) {
        displaysAsleep = asleep
        listener.checkQuietNow()
    }

    /// Levels as dB, so the log reads like the room: the level scale has -50 dB at 0 and 0 dB at 1.
    nonisolated static func describeThresholds(level: Float, noiseFloor: Float, startLevel: Float) -> String {
        func db(_ value: Float) -> String { String(format: "%.0f dB", value * 50 - 50) }
        return "level \(db(level)), noise floor \(db(noiseFloor)), start threshold \(db(startLevel))"
    }

    /// Follows `Config.voiceMode.wakeWord` and `Config.desktopControl.wakeWord`. Voice notes must be on too, since both transcribe
    /// through them. The microphone is open when either phrase is on.
    func apply(_ config: Config) {
        listener.setEnabled(config.voiceWakeName != nil || config.desktopWakeName != nil)
    }

    /// Opens the microphone again if it failed. Does nothing while listening, paused or off.
    func defaultInputChanged() { listener.retry() }

    /// The on-device speech model finished downloading. Starts the listener if it was waiting for the model.
    func speechModelReady() { listener.speechModelReady() }

    private static func describe(_ status: WakeWordListener.Status) -> String {
        switch status {
        case .off: return "off"
        case .starting: return "starting"
        case .waiting: return "waiting"
        case .paused(let reason): return "paused (\(reason))"
        case .inConversation: return "in conversation"
        case .unavailable(let message): return "unavailable (\(message))"
        }
    }

    private func woke(_ target: WakePhrase.Target, rest: String) {
        switch target {
        case .voice: wokeVoice(rest: rest)
        case .desktop:
            // The listener closed its microphone before this call. When desktop mode refuses to start nothing else reopens it.
            if !onDesktopWake(rest) { listener.conversationEnded() }
        }
    }

    private func wokeVoice(rest: String) {
        guard let spoken else { return }
        // This conversation ends on its own; one started with the shortcut does not.
        spoken.recorder.idleLimit = TimeInterval(ConfigStore.shared.config.voiceMode.silenceSeconds)
        spoken.recorder.start(withMessage: rest)
    }

    /// The on-device model is the only recognizer that runs before the phrase, so a Mac without it cannot listen.
    private static func speechModelProblem() -> String? {
        guard OnDeviceVoiceModels.isSupported else { return OnDeviceVoiceModels.unsupportedMessage }
        guard OnDeviceSpeech.shared.engine != nil, OnDeviceVoiceModels.shared.parakeetReady else {
            return "Listening for the wake phrase needs Parakeet. Download it in Settings > Models."
        }
        return nil
    }

    static func screenLocked() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
}
