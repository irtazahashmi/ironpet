import Foundation

/// What to do with the main window when the user switches to ironpet while the pet is hidden. With no pet there is no window
/// to show, so a switch from Cmd+Tab must bring the window forward like in any other app, on the section it last showed.
enum ActivationWindowRule {
    enum Action: Equatable {
        case nothing
        case deminiaturise
        case reopenWindow
    }

    /// - petShown: the pet is on screen. Cmd+Tab keeps activating the app and opens nothing then.
    /// - launchSettled: false while ironpet starts, so a start at login does not open the window.
    /// - coveringWindowShown: a covering window (main window, Settings, onboarding, a log) is on screen.
    /// - coveringWindowMinimised: a covering window is in the Dock.
    /// - modalUp: an alert or panel of ironpet's own runs modally.
    static func decide(petShown: Bool, launchSettled: Bool, coveringWindowShown: Bool,
                       coveringWindowMinimised: Bool, modalUp: Bool) -> Action {
        guard !petShown, launchSettled, !modalUp, !coveringWindowShown else { return .nothing }
        return coveringWindowMinimised ? .deminiaturise : .reopenWindow
    }

    static func shouldOpen(petShown: Bool, launchSettled: Bool, coveringWindowShown: Bool) -> Bool {
        decide(petShown: petShown, launchSettled: launchSettled, coveringWindowShown: coveringWindowShown,
               coveringWindowMinimised: false, modalUp: false) == .reopenWindow
    }
}
