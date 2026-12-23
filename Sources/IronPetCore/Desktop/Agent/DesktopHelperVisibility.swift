import Foundation

/// What shows of the helper at a moment (S282). With the mode off there is no flame and no label, whatever the reason and whether a task
/// was running. The off notice, when there is one, shows as a card by the pet's spot. With the mode on the flame shows, and the words
/// under it come from `DesktopStatusModel`, so this rule leaves `labelText` empty.
package struct DesktopHelperVisibility: Equatable {
    package var flame: Bool
    package var label: Bool
    package var labelText: String?
    /// The notice card by the flame (mode on) or by the pet (mode off).
    package var bubble: String?

    /// The line for a user-caused off that stopped a running task.
    package static let stoppedWithTask = "Stopped: desktop mode turned off."

    package static func make(modeOn: Bool, taskRunning: Bool, offReason: DesktopModeOffReason?, notice: String? = nil) -> DesktopHelperVisibility {
        guard !modeOn else {
            return DesktopHelperVisibility(flame: true, label: true, labelText: nil, bubble: notice)
        }
        var bubble: String?
        if let reason = offReason {
            if reason.notifies { bubble = reason.text } else if taskRunning { bubble = stoppedWithTask }
        }
        return DesktopHelperVisibility(flame: false, label: false, labelText: nil, bubble: bubble)
    }
}
