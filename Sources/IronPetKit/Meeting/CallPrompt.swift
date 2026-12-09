import Foundation

/// Decides when Ghost offers to record a call. It never records: the user's click does.
@MainActor
package final class CallPrompt {
    package enum Action: Equatable {
        case offerRecord(String)
        case offerStop(String)
    }

    /// Meetings are on and "Offer to record calls" is on.
    package var isEnabled: () -> Bool
    /// A meeting is already being set up, recorded or wrapped up.
    package var isBusy: () -> Bool
    /// The recording itself is running, not being set up, finished or summarized.
    package var isRecording: () -> Bool

    /// Apps whose current call the user declined. Cleared when the app releases the mic.
    package private(set) var snoozed: Set<String> = []
    /// The app whose call the user chose to record.
    package private(set) var recording: String?

    /// True while the "Stop recording?" offer is on screen.
    package private(set) var stopOffered = false

    package init(isEnabled: @escaping () -> Bool, isBusy: @escaping () -> Bool, isRecording: @escaping () -> Bool) {
        self.isEnabled = isEnabled
        self.isBusy = isBusy
        self.isRecording = isRecording
    }

    package func callStarted(_ app: String) -> Action? {
        guard isEnabled(), !isBusy(), !snoozed.contains(app) else { return nil }
        return .offerRecord(app)
    }

    package func callEnded(_ app: String) -> Action? {
        snoozed.remove(app)
        guard recording == app else { return nil }
        recording = nil
        stopOffered = isRecording()
        return stopOffered ? .offerStop(app) : nil
    }

    /// Call when the meeting phase changes. True when the stop offer is showing and the recording is no longer running,
    /// so the caller dismisses the bubble.
    package func phaseChanged() -> Bool {
        guard stopOffered, !isRecording() else { return false }
        stopOffered = false
        return true
    }

    /// Call when the user presses "Stop recording". True only while a recording is running, so a stale bubble stops nothing.
    package func stopPressed() -> Bool {
        stopOffered = false
        return isRecording()
    }

    /// Call when the offer bubble is closed by any other button.
    package func stopOfferClosed() { stopOffered = false }

    package func notNow(_ app: String) { snoozed.insert(app) }

    package func accepted(_ app: String) { recording = app }
}
