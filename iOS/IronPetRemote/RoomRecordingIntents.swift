import AppIntents
import Foundation
import IronPetKit
import WidgetKit

/// What the intents need from the recorder. The app's `MeetingRecorder` conforms; tests pass a fake.
@MainActor
protocol RoomRecording: AnyObject {
    var isRecording: Bool { get }
    /// True between `start()` and the microphone running or failing.
    var isStarting: Bool { get }
    /// Why the last start failed, in words for the person. Nil when it did not fail.
    var startFailure: String? { get }
    func start()
    /// Starts a recording that an `AudioRecordingIntent` asked for. The system needs a running Live Activity when the intent returns,
    /// so a recorder that cannot show one does not start and says why in `startFailure`.
    func start(requiringLiveActivity: Bool)
    func stop()
}

extension RoomRecording {
    func start(requiringLiveActivity: Bool) { start() }
    var isStarting: Bool { false }
    var startFailure: String? { nil }
}

/// Whether a room recording runs, kept where the widget extension can read it. The recorder writes it on every change. The Live Activity
/// carries the same fact for the lock screen, but a control cannot read an activity, so it reads this flag from the App Group.
struct RecordingControlState {
    static let key = "roomRecordingActive"
    static let controlKind = "dev.ironpet.control.roomRecording"
    /// The App Group suite the app and the widget extension share.
    static let groupID = "group.dev.ironpet.app"

    private let defaults: UserDefaults

    init(defaults: UserDefaults? = UserDefaults(suiteName: groupID)) {
        self.defaults = defaults ?? .standard
    }

    var isRecording: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }

    /// Writes the flag and asks the system to redraw the control when it changed.
    func update(_ recording: Bool) {
        guard isRecording != recording else { return }
        isRecording = recording
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: Self.controlKind) }
    }
}

/// Counts the requests from the system that are starting the microphone. The speech model load waits while one runs.
@MainActor
final class LaunchGate {
    static let shared = LaunchGate()
    private var active = 0
    var isIdle: Bool { active == 0 }
    func enter() { active += 1 }
    func leave() { active = max(0, active - 1) }
}

/// Hands a start or stop request from the system (the Action button, a control, the lock screen) to the recorder of the running app.
///
/// The intent can run before any view exists, because the system launches the app in the background for it. So the request does not
/// wait for the tabs. When no tabs registered a recorder, `fallback` names the recorder of the current mode: the phone's own recorder
/// when the app runs on its own, or the recorder of the paired Mac's queue. A Mac that is offline does not matter, because the audio
/// is on the phone's disk before anything is sent.
@MainActor
final class RecordingLaunch {
    static let shared = RecordingLaunch()

    /// How long a request waits for a recorder when there is no fallback.
    static var timeout: Duration = .seconds(10)
    /// How long a request waits for the microphone to start before it reports the start as running.
    static var startTimeout: Duration = .seconds(10)

    /// The recorder of the current mode, used when the tabs registered none. Set when the app starts.
    var fallback: (@MainActor () -> RoomRecording?)?
    /// Why the last request returned nil. Nil when no recorder was available at all.
    private(set) var lastFailure: String?

    /// Set by the tabs, cleared when they go away.
    var recorder: RoomRecording? {
        didSet {
            // The tabs can go away while the microphone still runs (the scene closes in the background). The recorder stays
            // reachable until it stops, so the next press stops this recording and does not wait for tabs that never return.
            if let old = oldValue, old !== recorder, old.isRecording { running = old }
            if recorder != nil { flush() }
        }
    }
    /// A recorder that was replaced or cleared while it recorded. The next request goes to it first.
    private var running: RoomRecording?
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// Sets `fallback` from the pairing in the Keychain. A background launch runs the intent before the app model has loaded or a view
    /// has appeared, and a weak reference to the model or the phone can be gone by then, so the closures hold what they need.
    func installFallback(credentials: @escaping () -> PairedDevice?, isDemo: @escaping @MainActor () -> Bool,
                         phone: @escaping @MainActor () -> RoomRecording?, paired: @escaping @MainActor () -> RoomRecording?) {
        fallback = {
            if isDemo() { return nil }
            return credentials() == nil ? phone() : paired()
        }
    }

    /// Drops the registered recorder and any recorder still remembered as running. For tests, which share this instance.
    func reset() {
        recorder = nil
        running = nil
        fallback = nil
        lastFailure = nil
    }

    /// Starts the recording when idle and stops it when it runs. Returns the state afterwards, or nil when no recorder was available or
    /// the microphone did not start (`lastFailure` has the reason).
    func toggle() async -> Bool? { await apply { !$0.isRecording } }

    /// Brings the recording to `wanted`. Returns the state afterwards, or nil as `toggle()` does.
    func set(_ wanted: Bool) async -> Bool? { await apply { _ in wanted } }

    private func apply(_ wanted: (RoomRecording) -> Bool) async -> Bool? {
        lastFailure = nil
        guard let recorder = await available() else { return nil }
        let target = wanted(recorder)
        if target != recorder.isRecording {
            if recorder.isRecording {
                recorder.stop()
            } else {
                // Nothing else loads while the request starts, so a slow model load cannot hold up the microphone.
                LaunchGate.shared.enter()
                defer { LaunchGate.shared.leave() }
                recorder.start(requiringLiveActivity: true)
                // The microphone starts a moment later. A refusal (no access, a call) must reach the person, not vanish.
                let deadline = ContinuousClock.now + Self.startTimeout
                while recorder.isStarting, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
                // Returning success without a running recording makes AppIntents end the process, so a start that did not finish
                // in time is stopped and reported as a failure.
                if recorder.isStarting {
                    recorder.stop()
                    lastFailure = "The microphone did not start in time."
                    return nil
                }
                if !recorder.isRecording {
                    lastFailure = recorder.startFailure ?? "The microphone did not start."
                    return nil
                }
            }
        }
        return target
    }

    private func available() async -> RoomRecording? {
        if let current = current() { return current }
        if fallback != nil { return nil }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: Self.timeout)
            guard !Task.isCancelled else { return }
            self?.waiting.removeValue(forKey: id)?.resume(returning: false)
        }
        defer { timer.cancel() }
        let registered = await withCheckedContinuation { waiting[id] = $0 }
        return registered ? current() : nil
    }

    private func current() -> RoomRecording? {
        if let running, running.isRecording { return running }
        running = nil
        return recorder ?? fallback?()
    }

    private func flush() {
        let all = waiting
        waiting = [:]
        for continuation in all.values { continuation.resume(returning: true) }
    }
}

enum RecordingIntentError: Error, CustomLocalizedStringResourceConvertible {
    /// No recorder was available.
    case notReady
    /// The recorder tried and the microphone did not start. The text is the reason.
    case failed(String)

    /// The error for a request that returned nil.
    @MainActor static var current: RecordingIntentError {
        RecordingLaunch.shared.lastFailure.map(RecordingIntentError.failed) ?? .notReady
    }

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "IronPet could not start recording. Open the app and try again."
        case .failed(let reason): "IronPet could not start recording. \(reason)"
        }
    }
}

/// The Action button and lock screen entry to a room recording. The first run starts it, the next run stops it.
/// `AudioRecordingIntent` lets the system run it in the app's process in the background, with the microphone, without unlocking
/// the phone. Needs iOS 18; on iOS 17 the shortcut is not offered.
@available(iOS 18.0, *)
struct ToggleRoomRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start IronPet recording"
    // App Store Connect rejects intent metadata that names an Apple product (ITMS-90626), so no "Mac" or "iPhone" here.
    static let description = IntentDescription("Records the room and saves the audio as a meeting. Run it again to stop.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await RecordingLaunch.shared.toggle() != nil else { throw RecordingIntentError.current }
        return .result()
    }
}

/// The toggle of the control in Control Center. The system passes the new position of the switch as `value`.
@available(iOS 18.0, *)
struct SetRoomRecordingIntent: SetValueIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start IronPet recording"
    static let isDiscoverable = false
    static let openAppWhenRun = false

    @Parameter(title: "Recording")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await RecordingLaunch.shared.set(value) != nil else { throw RecordingIntentError.current }
        return .result()
    }
}

/// Tells the control whether to show the switch on. Reads the flag the recorder keeps in the App Group.
@available(iOS 18.0, *)
struct RecordingControlValueProvider: ControlValueProvider {
    var state = RecordingControlState()

    var previewValue: Bool { false }

    func currentValue() async throws -> Bool { state.isRecording }
}
