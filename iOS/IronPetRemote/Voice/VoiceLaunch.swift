import Foundation
import IronPetKit
import os

/// Why voice mode did not start. Each case has its own message, so the notification says what to fix.
enum VoiceStartFailure: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case notPaired
    case macUnreachable
    case microphoneDenied
    case microphoneBusy
    case microphoneInterrupted
    case microphoneUnavailable(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notPaired: "IronPet is not paired with a Mac. Open the app and scan the code your Mac shows."
        case .macUnreachable: "IronPet could not reach your Mac. Check that it is awake and on the same network."
        case .microphoneDenied: "IronPet has no access to the microphone. Allow it in Settings > IronPet > Microphone."
        case .microphoneBusy: "The microphone is busy because a call or another app is using it. Try again when that ends."
        case .microphoneInterrupted: "The microphone was interrupted by the system, for example by a call or Siri. Try again."
        case .microphoneUnavailable(let reason): "The microphone is not available: \(reason)"
        }
    }
}

/// Starts voice mode for a request from the system (the Action button, Shortcuts, the lock screen).
///
/// The system can launch the app in the background for the request, and then no SwiftUI view exists. So this type does not wait for
/// the tabs. It reads the pairing from the Keychain, builds the voice model itself, and the tabs later use the same model.
/// A recording intent that is not voice mode (#472) can reuse `model(for:)`, `activity` and `VoiceStartFailure`.
@MainActor
final class VoiceLaunch {
    static let shared = VoiceLaunch()
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-launch")

    /// The pairing, read when a request comes in. Set when the app starts.
    var credentials: () -> PairedDevice? = { nil }
    /// Builds the voice model for one paired Mac.
    var makeModel: (IronPetClient) -> VoiceModel = VoiceLaunch.liveModel
    /// The clock of the level throttle. Tests replace it.
    var now: () -> Date = Date.init
    /// Runs the trailing level update. Tests replace it.
    var schedule: ActivitySchedule = sleepThenRun
    /// The Live Activity that shows what voice mode does.
    var activity: any VoiceActivityControlling = VoiceListeningActivity()

    private var current: (token: String?, model: VoiceModel)?
    private var stopObserver: NSObjectProtocol?

    init() {
        stopObserver = NotificationCenter.default.addObserver(forName: .stopVoiceMode, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.stop() }
        }
    }

    /// The voice model of this pairing. The tabs and the intent share it, so a request that starts the app and the screen that
    /// shows up after it talk to one model. A new token (paired again) gets a new model.
    func model(for client: IronPetClient) -> VoiceModel {
        if let current, current.token == client.token { return current.model }
        if let current {
            current.model.onVoiceModeChange = nil
            current.model.onActivity = nil
            current.model.stop()
        }
        let model = makeModel(client)
        current = (client.token, model)
        return model
    }

    /// Starts voice mode and shows the Live Activity. Returns nil when the phone listens, or the reason it does not.
    func start() async -> VoiceStartFailure? {
        guard let device = credentials() else {
            Self.logger.error("no pairing in the Keychain, so voice mode cannot start")
            return .notPaired
        }
        let model = model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        Self.logger.info("starting voice mode")
        // iOS activates the recording session of an AudioRecordingIntent from the background only while a Live Activity shows it,
        // so the activity starts before the session does.
        let shown = activity.start()
        if !shown { Self.logger.error("Live Activities are unavailable, so iOS may refuse the microphone from the background") }
        let throttle = ActivityThrottle<VoiceListeningAttributes.ContentState>(now: now, schedule: schedule) { [weak self] in self?.activity.update($0) }
        model.onActivity = { throttle.submit($0) }
        guard await model.startVoiceMode() else {
            activity.end()
            let failure = model.startFailure ?? .macUnreachable
            Self.logger.error("voice mode did not start: \(String(describing: failure), privacy: .public)")
            return failure
        }
        model.onVoiceModeChange = { [weak self, weak model] on in
            // The model sets the reason before it turns voice mode off, so the last content already names it.
            if !on { self?.endActivity(model) }
        }
        Self.logger.info("voice mode listens")
        return nil
    }

    private func endActivity(_ model: VoiceModel?) {
        let content = model.map { VoiceActivityMapping.content($0.activitySnapshot) } ?? .init(phase: .stopped)
        activity.end(content)
    }

    /// The tap on the pet: ends voice mode when it runs, wherever it started, and starts it otherwise.
    /// Returns nil when the tap worked, or the reason voice mode did not start.
    func toggle() async -> VoiceStartFailure? {
        // The model of the pairing that is current now, not one left from an earlier pairing.
        if let device = credentials(), model(for: IronPetClient(endpoint: device.endpoint, token: device.token)).voiceModeOn {
            await stop()
            return nil
        }
        return await start()
    }

    /// The Stop button of the Live Activity.
    func stop() async {
        guard let model = current?.model, model.voiceModeOn else {
            activity.end()
            return
        }
        await model.voiceModeTapped()
    }

    static func liveModel(for client: IronPetClient) -> VoiceModel {
        #if DEBUG
        if DebugVoice.enabled {
            return VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { SilentVoiceChannel() }, makeMic: { PulseMicSource() })
        }
        #endif
        return VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { client.openVoiceChannel() }, makeMic: { EngineMicSource(voiceProcessing: true) })
    }
}
