import Foundation

/// How the desktop shortcut listens: live, with Parakeet transcribing as the user talks, or the recorder of the voice shortcut, which
/// waits out an end pause and transcribes once.
package enum DesktopListenMode: Equatable {
    case live, recorder

    /// Live needs the setting on and Parakeet loaded. The first load on a Mac compiles the model for minutes, and until it is done the
    /// recorder runs, so a press never waits for the model.
    package static func choose(actWhileTalking: Bool, parakeetLoaded: Bool) -> DesktopListenMode {
        actWhileTalking && parakeetLoaded ? .live : .recorder
    }
}
