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
    case liveActivityUnavailable
    case liveActivityRefused(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notPaired: "IronPet is not paired with a Mac. Open the app and scan the code your Mac shows."
        case .macUnreachable: "IronPet could not reach your Mac. Check that it is awake and on the same network."
        case .microphoneDenied: "IronPet has no access to the microphone. Allow it in Settings > IronPet > Microphone."
        case .microphoneBusy: "The microphone is busy because a call or another app is using it. Try again when that ends."
        case .microphoneInterrupted: "The microphone was interrupted by the system, for example by a call or Siri. Try again."
        case .microphoneUnavailable(let reason): "The microphone is not available: \(reason)"
        case .liveActivityUnavailable: "IronPet needs Live Activities to listen from the background. Turn them on in Settings > IronPet."
        case .liveActivityRefused(let reason): "iOS refused the Live Activity that listening from the background needs: \(reason)"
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

    /// How long a request from the system waits for the microphone to start before it reports a failure.
    static var startTimeout: Duration = .seconds(10)

    private var current: (token: String?, model: VoiceModel)?
    private var stopObserver: NSObjectProtocol?
    /// The voice model of the phone's own agent, which the tabs build themselves. The Stop button of the activity stops it too.
    private weak var phone: VoiceModel?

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
        attachActivity(to: model)
        return model
    }

    /// Starts voice mode and shows the Live Activity. Returns nil when the phone listens, or the reason it does not.
    /// With `requireActivity` (a request from the system) it fails when the Live Activity does not show, because the system ends the
    /// process of an `AudioRecordingIntent` that returns without one (#964). The first request is never throttled: the throttle only
    /// paces the updates after it.
    func start(requireActivity: Bool = false, device known: PairedDevice? = nil) async -> VoiceStartFailure? {
        guard let device = known ?? credentials() else {
            Self.logger.error("no pairing in the Keychain, so voice mode cannot start")
            return .notPaired
        }
        let model = model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        Self.logger.info("starting voice mode")
        // iOS activates the recording session of an AudioRecordingIntent from the background only while a Live Activity shows it,
        // so the activity starts before the session does.
        let shown = activity.start()
        if !shown.isShown {
            Self.logger.error("the Live Activity did not show, so iOS may refuse the microphone from the background")
            if requireActivity {
                switch shown {
                case .refused(let refusal): return .liveActivityRefused(refusal.reason)
                default: return .liveActivityUnavailable
                }
            }
        }
        LaunchGate.shared.enter()
        defer { LaunchGate.shared.leave() }
        let started = await startWithin(model, timeout: requireActivity ? Self.startTimeout : nil)
        guard started == true else {
            activity.end()
            let failure: VoiceStartFailure = started == nil ? .microphoneUnavailable("it did not start in time.") : model.startFailure ?? .macUnreachable
            Self.logger.error("voice mode did not start: \(String(describing: failure), privacy: .public)")
            return failure
        }
        Self.logger.info("voice mode listens")
        return nil
    }

    /// Starts voice mode and gives up after `timeout`. A request from the system that returns while the microphone still starts ends
    /// the process (#964), so a start that hangs (the permission prompt, a busy audio session) counts as a failure. A start that
    /// finishes late is turned off again. Nil when it timed out.
    private func startWithin(_ model: VoiceModel, timeout: Duration?) async -> Bool? {
        guard let timeout else { return await model.startVoiceMode() }
        let start = Task { await model.startVoiceMode() }
        let result = await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await start.value }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if let result { return result }
        Task {
            if await start.value, model.voiceModeOn { await model.voiceModeTapped() }
        }
        return nil
    }

    /// The one path of the listening Live Activity, for every way voice mode starts (the pet, the Chat tab, the Action button, a
    /// shortcut). The model turns voice mode on only once the microphone is open, so the activity never claims a listening that does not
    /// run. It ends, with the reason when there is one, when voice mode turns off, whether the person stopped it or it failed.
    func attachActivity(to model: VoiceModel) {
        if model !== current?.model { phone = model }
        let throttle = ActivityThrottle<VoiceListeningAttributes.ContentState>(now: { [weak self] in self?.now() ?? Date() },
                                                                                 schedule: { [weak self] delay, run in (self?.schedule ?? sleepThenRun)(delay, run) }) { [weak self] in self?.activity.update($0) }
        model.onActivity = { throttle.submit($0) }
        model.onVoiceModeChange = { [weak self, weak model] on in
            guard let self else { return }
            if on {
                // A request from the system started it already, and `start()` then returns `.shown` at once.
                _ = self.activity.start()
            } else {
                // The model sets the reason before it turns voice mode off, so the last content already names it.
                self.endActivity(model)
            }
        }
    }

    private func endActivity(_ model: VoiceModel?) {
        let content = model.map { VoiceActivityMapping.content($0.activitySnapshot) } ?? .init(phase: .stopped)
        activity.end(content)
    }

    /// The tap on the pet: ends voice mode when it runs, wherever it started, and starts it otherwise.
    /// Returns nil when the tap worked, or the reason voice mode did not start.
    func toggle(requireActivity: Bool = false) async -> VoiceStartFailure? {
        // The model of the pairing that is current now, not one left from an earlier pairing.
        let device = credentials()
        if let device, model(for: IronPetClient(endpoint: device.endpoint, token: device.token)).voiceModeOn {
            await stop()
            return nil
        }
        return await start(requireActivity: requireActivity, device: device)
    }

    /// The Stop button of the Live Activity.
    func stop() async {
        guard let model = [current?.model, phone].lazy.compactMap({ $0 }).first(where: \.voiceModeOn) else {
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
        return VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { client.openVoiceChannel() }, makeMic: { EngineMicSource(voiceProcessing: true) },
                          call: VoiceCall.controller())
    }
}
