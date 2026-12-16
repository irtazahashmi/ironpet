import AppIntents
import Foundation
import WidgetKit

/// Whether a room recording runs, kept where the widget extension can read it. The recorder writes it on every change. The Live Activity
/// carries the same fact for the lock screen, but a control cannot read an activity, so it reads this flag from the App Group.
public struct RecordingControlState {
    public static let key = "roomRecordingActive"
    public static let controlKind = "dev.ironpet.control.roomRecording"
    /// The App Group suite the app and the widget extension share.
    public static let groupID = "group.dev.ironpet.app"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults? = UserDefaults(suiteName: groupID)) {
        self.defaults = defaults ?? .standard
    }

    public var isRecording: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }

    /// Writes the flag and asks the system to redraw the control when it changed.
    public func update(_ recording: Bool) {
        guard isRecording != recording else { return }
        isRecording = recording
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: Self.controlKind) }
    }
}

/// Who answers a request from the control. Only the app sets `handler`, because only the app has a recorder. The widget extension links
/// this framework for the intent's type, and the app hosts the intent (`IronPetIntentsPackage`), so the system runs `perform()` in the app.
@MainActor
public enum RoomRecordingRequests {
    /// Starts (true) or stops (false) the recording. Throws the reason it could not. Set once when the app starts.
    public static var handler: ((Bool) async throws -> Void)?
}

/// Raised when the intent runs in a process without the app's recorder.
public struct RoomRecordingNotInAppError: Error, CustomLocalizedStringResourceConvertible {
    public var localizedStringResource: LocalizedStringResource { "IronPet could not start recording. Open the app and try again." }
}

/// The toggle of the control in Control Center. The system passes the new position of the switch as `value`.
@available(iOS 18.0, *)
public struct SetRoomRecordingIntent: SetValueIntent, AudioRecordingIntent, LiveActivityIntent {
    public static let title: LocalizedStringResource = "Start IronPet recording"
    public static let isDiscoverable = false
    public static let openAppWhenRun = false

    @Parameter(title: "Recording")
    public var value: Bool

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let handler = RoomRecordingRequests.handler else { throw RoomRecordingNotInAppError() }
        try await handler(value)
        return .result()
    }
}

/// Lets the app host the intents of this framework, so their metadata is in the app and not in the widget extension.
@available(iOS 17.4, *)
public struct IronPetIntentsPackage: AppIntentsPackage {}
