import Foundation

/// What the desktop agent looks like to the user right now. The pet and the helper's avatar both follow it.
package enum DesktopPresence: String, CaseIterable, Equatable {
    case idle, activated, listening, gotIt, onTheWay, clicking, typing, dragging, correction, changingCourse, paused, asking, finished, anythingElse, failed

    /// The presence while a tool call runs.
    package static func acting(_ call: DesktopToolCall) -> DesktopPresence {
        switch call.name {
        case "press", "click", "click_at", "focus", "show_menu": return .clicking
        case "type_text", "set_value", "edit_text": return .typing
        case "drag": return .dragging
        default: return .onTheWay
        }
    }
}

package enum DesktopLantern {
    /// Microphone loudness (RMS of a chunk, 0 to 1) as a 0 to 1 level. Quiet rooms read 0, normal speech about 0.5 to 0.8.
    package static func level(rms: Float) -> Double {
        let floor: Float = 0.012
        guard rms > floor else { return 0 }
        // Decibels against a loud-speech ceiling, so the ring moves with perceived loudness and not with raw amplitude.
        let db = 20 * log10(Double(rms))
        let low = 20 * log10(Double(floor)), high = -12.0
        return max(0, min(1, (db - low) / (high - low)))
    }
}

/// How long the avatar holds the look of a request's end before it goes back to listening, or to the pet.
package enum DesktopAvatarHold {
    package static let done = 1.4
    package static let stopped = 1.0

    /// Seconds the end of a request shows. A failure stays as long as its card.
    package static func seconds(_ result: DesktopAvatarLook.Result) -> Double {
        switch result {
        case .done: return done
        case .stopped: return stopped
        case .failed: return DesktopCard.failureSeconds
        case .handedOver: return 0
        }
    }
}

/// Smooths the level so the ring rises quickly and falls slowly. Time is the audio time of the chunks, so a test drives it.
package struct DesktopLevelSmoother {
    package private(set) var value: Double = 0

    package init() {}

    package mutating func add(_ level: Double, seconds: Double) {
        let rate = level > value ? 14.0 : 4.0
        value += (level - value) * min(1, rate * seconds)
    }

    package mutating func reset() { value = 0 }
}

/// How the pet reacts. The pet stays where it is: only its animation changes, and only to rows every pet has or to the fallback row.
package enum DesktopPetReaction {
    package static func mood(for presence: DesktopPresence) -> PetMood? {
        switch presence {
        case .idle: return nil
        case .activated, .gotIt, .correction, .anythingElse: return .attentive
        case .listening: return .listening
        case .onTheWay, .clicking, .typing, .dragging, .changingCourse: return .working
        case .paused, .asking: return .needsInput
        case .finished: return .done
        case .failed: return .failed
        }
    }

    /// The row to play: the mood's own row, else the fallback row of pets without ironpet's extra rows, else idle.
    package static func row(for presence: DesktopPresence, has: (AtlasRow) -> Bool) -> AtlasRow {
        guard let mood = mood(for: presence) else { return .idle }
        if has(mood.row) { return mood.row }
        return has(mood.fallbackRow) ? mood.fallbackRow : .idle
    }

    /// The pet is never moved, resized or walked to a window during a task.
    package static let movesPet = false
}

/// How much the overlay moves. With Reduce Motion nothing flies and nothing flickers: things appear and fade.
package struct DesktopMotionPlan: Equatable {
    package var flies: Bool
    package var flickers: Bool
    package var fades: Bool

    package static func make(reduceMotion: Bool) -> DesktopMotionPlan {
        DesktopMotionPlan(flies: !reduceMotion, flickers: !reduceMotion, fades: true)
    }

    /// Seconds the companion takes to fly `distance` points. Zero with Reduce Motion. Never waited for: the action runs meanwhile.
    package func flight(distance: Double) -> Double {
        guard flies else { return 0 }
        return min(0.45, max(0.18, 0.18 + distance / 2400))
    }
}

extension DesktopPresence {
    /// The controller's own modes, as the Mac controller keeps them.
    package enum Mode: Equatable { case listening, working, paused, asking, finished, failed }

    /// The presence for the controller's state. `step` is what the agent reported while it works.
    /// `playingDone` keeps the Done look for a moment after a request, before an open microphone shows the Listening look.
    package static func derive(mode: Mode, starting: Bool, gotIt: Bool, step: DesktopPresence?, micOpen: Bool, playingDone: Bool = false) -> DesktopPresence {
        switch mode {
        case .listening: return .listening
        case .working:
            if starting { return .activated }
            if gotIt { return .gotIt }
            return step ?? .onTheWay
        case .paused: return .paused
        case .asking: return .asking
        case .finished: return micOpen && !playingDone ? .anythingElse : .finished
        case .failed: return .failed
        }
    }
}
