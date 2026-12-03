import AppIntents
import Foundation
import WidgetKit

/// What the intents need from the recorder. The app's `MeetingRecorder` conforms; tests pass a fake.
@MainActor
protocol RoomRecording: AnyObject {
    var isRecording: Bool { get }
    func start()
    func stop()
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

/// Hands a start or stop request from the system (the Action button, a control, the lock screen) to the recorder of the running app.
///
/// The intent can run before the tabs exist, because the system launches the app in the background for it. The request then waits
/// until the tabs register the recorder, or until the timeout passes.
@MainActor
final class RecordingLaunch {
    static let shared = RecordingLaunch()

    /// How long a request waits for the tabs to come up. An unpaired app never registers a recorder.
    static var timeout: Duration = .seconds(10)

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

    /// Drops the registered recorder and any recorder still remembered as running. For tests, which share this instance.
    func reset() {
        recorder = nil
        running = nil
    }

    /// Starts the recording when idle and stops it when it runs. Returns the state afterwards, or nil when no recorder registered in time.
    func toggle() async -> Bool? { await apply { !$0.isRecording } }

    /// Brings the recording to `wanted`. Returns the state afterwards, or nil when no recorder registered in time.
    func set(_ wanted: Bool) async -> Bool? { await apply { _ in wanted } }

    private func apply(_ wanted: (RoomRecording) -> Bool) async -> Bool? {
        guard let recorder = await available() else { return nil }
        let target = wanted(recorder)
        if target != recorder.isRecording {
            if recorder.isRecording { recorder.stop() } else { recorder.start() }
        }
        return target
    }

    private func available() async -> RoomRecording? {
        if let current = current() { return current }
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
        return recorder
    }

    private func flush() {
        let all = waiting
        waiting = [:]
        for continuation in all.values { continuation.resume(returning: true) }
    }
}

enum RecordingIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady

    var localizedStringResource: LocalizedStringResource {
        "IronPet could not start recording. Open the app and check that it is paired with your Mac."
    }
}

/// The Action button and lock screen entry to a room recording. The first run starts it, the next run stops it.
/// `AudioRecordingIntent` lets the system run it in the app's process in the background, with the microphone, without unlocking
/// the phone. Needs iOS 18; on iOS 17 the shortcut is not offered.
@available(iOS 18.0, *)
struct ToggleRoomRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start IronPet recording"
    // App Store Connect rejects intent metadata that names an Apple product (ITMS-90626), so no "Mac" or "iPhone" here.
    static let description = IntentDescription("Records the room and sends the audio to your computer as a meeting. Run it again to stop.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await RecordingLaunch.shared.toggle() != nil else { throw RecordingIntentError.notReady }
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
        guard await RecordingLaunch.shared.set(value) != nil else { throw RecordingIntentError.notReady }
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
