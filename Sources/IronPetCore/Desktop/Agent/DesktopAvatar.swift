import Foundation

/// The helper's avatar has 11 looks. The avatar is the helper's only indicator: no capsule, no bubble.
package enum DesktopAvatarLook: String, CaseIterable, Equatable {
    /// Inside the pet. Nothing on screen.
    case off
    /// The microphone is open and nobody speaks. Also the open mic after a task, a pause and the moment after a hand-over.
    case listening
    /// The microphone is open and somebody speaks. The avatar keeps its size, and the ring follows the voice.
    case hearing
    case gotIt
    case thinking
    case actingClick
    case actingTyping
    case asking
    case done
    case failed
    case stopped

    /// How a finished request ended, as far as the avatar shows it.
    package enum Result: Equatable { case done, failed, stopped, handedOver }

    /// The level above which a listening avatar shows the Hearing look.
    package static let hearingLevel = 0.08

    /// The look for the controller's state. `agentThinking` is true while the model thinks and no tool runs. `result` is how the last
    /// request ended, while it still shows. `level` is the smoothed microphone level. While a `wait` runs (`waiting`) the helper only
    /// listens: the look is the listening one, never thinking and never acting.
    package static func look(presence: DesktopPresence, agentThinking: Bool, result: Result?, modeOn: Bool, micOpen: Bool, level: Double = 0,
                             waiting: Bool = false) -> DesktopAvatarLook {
        switch result {
        case .stopped?: return .stopped
        case .failed?: return .failed
        case .handedOver?: return listeningLook(micOpen: micOpen, level: level)
        case .done?, nil: break
        }
        if waiting, result == nil {
            switch presence {
            case .gotIt, .onTheWay, .correction, .changingCourse, .clicking, .dragging, .typing: return listeningLook(micOpen: micOpen, level: level)
            default: break
            }
        }
        switch presence {
        case .idle: return modeOn ? listeningLook(micOpen: micOpen, level: level) : .off
        case .listening, .paused, .anythingElse: return listeningLook(micOpen: micOpen, level: level)
        case .activated: return .gotIt
        case .gotIt: return agentThinking ? .thinking : .gotIt
        case .onTheWay, .correction, .changingCourse: return agentThinking ? .thinking : .actingClick
        case .clicking, .dragging: return .actingClick
        case .typing: return .actingTyping
        case .asking: return .asking
        case .finished: return .done
        case .failed: return .failed
        }
    }

    private static func listeningLook(micOpen: Bool, level: Double) -> DesktopAvatarLook {
        micOpen && level > hearingLevel ? .hearing : .listening
    }

    /// Whether the ring shows: while the microphone is open, in any look that is on screen.
    /// With the mode on the ring stays through the Done, Failed and Stopped looks: it shows that the helper listens (part AL).
    package func showsRing(micOpen: Bool, modeOn: Bool = false) -> Bool {
        guard micOpen, self != .off else { return false }
        return modeOn || (self != .done && self != .failed && self != .stopped)
    }
}

/// The ring around the avatar. It is the only thing that follows the microphone.
package struct DesktopAvatarRing: Equatable {
    /// Ring diameter as a multiple of the avatar's.
    package var scale: Double
    /// 0 to 1.
    package var opacity: Double
    /// Seconds for one pulse. Zero means no pulse.
    package var pulsePeriod: Double

    /// `level` is the smoothed level, 0 to 1. With Reduce Motion only the brightness changes: the ring keeps its size and does not pulse.
    package static func make(level: Double, reduceMotion: Bool) -> DesktopAvatarRing {
        let level = max(0, min(1, level))
        let opacity = 0.2 + 0.7 * level
        if reduceMotion { return DesktopAvatarRing(scale: 1.35, opacity: opacity, pulsePeriod: 0) }
        return DesktopAvatarRing(scale: 1.2 + 0.5 * level, opacity: opacity, pulsePeriod: 2.4 - 1.8 * level)
    }
}

/// What the avatar and the pet do when desktop mode turns on or off.
extension DesktopMotionPlan {
    /// Seconds the avatar takes to pop out of the pet and settle: the squash, the puff, then the arc.
    package var appearSeconds: Double { flies ? 1.1 : 0.15 }
    /// Seconds the avatar takes to hop and spin back into the pet.
    package var disappearSeconds: Double { flies ? 0.8 : 0.15 }
    /// Whether the pet squashes for on and off.
    package var squashesPet: Bool { flies }
}
