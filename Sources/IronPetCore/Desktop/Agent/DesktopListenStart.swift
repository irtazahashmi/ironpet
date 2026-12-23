import Foundation

/// What the desktop shortcut does with the speech engine as it is. There is one way to listen: the microphone stays open and every
/// finished sentence goes to the agent. So the choice is only whether it can start now.
package enum DesktopListenStart: Equatable {
    /// Turn the mode on and listen.
    case listen
    /// The model is loading or compiling: turn the mode on with "Loading speech…" and listen the moment it is loaded.
    case waitForModel
    /// Say this one line and leave the mode off.
    case problem(String)

    package static func decide(engine: DesktopSTT.Engine, parakeet: DesktopSTT.ParakeetState, hasKeyIfRequired: Bool = true) -> DesktopListenStart {
        if case .device = engine, parakeet == .preparing { return .waitForModel }
        if let problem = DesktopSTT.problem(engine, parakeet: parakeet, hasKeyIfRequired: hasKeyIfRequired) { return .problem(problem) }
        return .listen
    }
}
