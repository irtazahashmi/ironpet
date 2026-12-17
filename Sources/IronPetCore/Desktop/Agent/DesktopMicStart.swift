import Foundation

/// The start of a live request: what the pill says until sound really arrives, and the log rows for the microphone. The pill never
/// says "Listening…" before the first audio buffer, so a slow start shows as a start and not as a lost first second.
package struct DesktopMicStart {
    package static let startingTitle = "Starting the microphone…"
    package static let listeningTitle = "Listening…"

    package private(set) var heardAudio = false

    package init() {}

    package var title: String { heardAudio ? Self.listeningTitle : Self.startingTitle }

    /// The microphone permission check ended. `since` is when the shortcut was pressed.
    package func permissionChecked(timing: DesktopTiming, since: Date) {
        timing.add("microphone permission", since: since)
    }

    /// The microphone engine started. `began` is when the start call began, so the row is the time the start itself took.
    package func micStarted(timing: DesktopTiming, began: Date) {
        timing.add("microphone start", since: began, note: "engine start only, no audio yet")
    }

    /// An audio buffer arrived. True the first time, and only then is the pill "Listening…".
    package mutating func audio(timing: DesktopTiming, since: Date) -> Bool {
        guard !heardAudio else { return false }
        heardAudio = true
        timing.add("first audio", since: since, note: "after the shortcut")
        return true
    }
}
