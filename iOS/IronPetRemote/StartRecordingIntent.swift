import AppIntents
import Foundation

/// Hands a start request from the system (the Action button, Shortcuts, the lock screen) to the room recorder of the running app.
///
/// The system can launch the app in the background for the intent, before the tabs exist. The request then waits until the tabs
/// register their handler, or until the timeout passes. An unpaired app never registers one.
@MainActor
final class RecordLaunch {
    static let shared = RecordLaunch()

    /// How long a request waits for the tabs to come up.
    static var timeout: Duration = .seconds(10)

    /// Starts a recording, or keeps the one that runs, and returns true once the phone records and its Live Activity is up. Set by the tabs, cleared when they go away.
    var handler: (() async -> Bool)? {
        didSet { if handler != nil { flush() } }
    }
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// Starts recording now, or as soon as the tabs register. False when nothing registered within the timeout.
    func start() async -> Bool {
        if let handler { return await handler() }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: Self.timeout)
            guard !Task.isCancelled else { return }
            self?.waiting.removeValue(forKey: id)?.resume(returning: false)
        }
        defer { timer.cancel() }
        let registered = await withCheckedContinuation { waiting[id] = $0 }
        guard registered, let handler else { return false }
        return await handler()
    }

    private func flush() {
        let all = waiting
        waiting = [:]
        for continuation in all.values { continuation.resume(returning: true) }
    }
}

enum RecordIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady

    var localizedStringResource: LocalizedStringResource {
        "IronPet could not start recording. Open the app and pair it with your computer first."
    }
}

/// The Action button and lock screen entry to room recording. `AudioRecordingIntent` lets the system run it in the app's process in
/// the background, with the microphone, without unlocking the phone. Needs iOS 18; on iOS 17 the shortcut is not offered.
@available(iOS 18.0, *)
struct StartRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start recording"
    // App Store Connect rejects intent metadata that names an Apple product (ITMS-90626), so no "Mac" or "iPhone" here.
    static let description = IntentDescription("Records the room as a meeting. IronPet shows a timer and sends the audio when you stop.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await RecordLaunch.shared.start() else { throw RecordIntentError.notReady }
        return .result()
    }
}
