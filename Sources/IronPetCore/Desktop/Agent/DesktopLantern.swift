import Foundation

/// What the desktop agent looks like to the user right now. One value per state of the "Lantern" look: the pet, the lantern's flame
/// and the capsule all follow it.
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

/// The lantern's flame. `height` is 0 to 1.
package struct DesktopFlame: Equatable {
    package enum Mode: Equatable {
        /// No lantern at all.
        case hidden
        /// Unlit: failed.
        case out
        /// Burns low: the microphone is open and nobody speaks.
        case low
        /// Follows the voice.
        case follow
        /// Stands still, at "Got it".
        case still
        /// Burns evenly while the agent works.
        case steady
        /// The blue pilot light of a pause.
        case blue
        /// Jumps once: finished.
        case jump
    }

    package var mode: Mode
    package var height: Double

    package init(_ mode: Mode, height: Double = 0.5) {
        self.mode = mode
        self.height = height
    }
}

package enum DesktopLantern {
    /// The flame for a state. `micOpen` and `level` (0 to 1, already smoothed) say whether the user can be heard and how loud.
    /// With `modeOn`, the idle state is a low flame instead of none, so the companion stays beside the pet while desktop mode is on.
    package static func flame(presence: DesktopPresence, micOpen: Bool, level: Double, modeOn: Bool = false) -> DesktopFlame {
        let speaking = micOpen && level > 0.08
        switch presence {
        case .idle: return modeOn ? DesktopFlame(.low, height: 0.22) : DesktopFlame(.hidden, height: 0)
        case .failed: return DesktopFlame(.out, height: 0)
        case .paused: return DesktopFlame(.blue, height: 0.35)
        case .finished: return DesktopFlame(.jump, height: 0.8)
        case .gotIt: return DesktopFlame(.still, height: 0.5)
        case .listening: return DesktopFlame(.follow, height: max(0.2, min(1, level)))
        case .activated: return DesktopFlame(.steady, height: 0.4)
        case .anythingElse, .asking, .onTheWay, .clicking, .typing, .dragging, .correction, .changingCourse:
            if speaking { return DesktopFlame(.follow, height: min(1, level)) }
            return micOpen ? DesktopFlame(.low, height: 0.22) : DesktopFlame(.steady, height: 0.55)
        }
    }

    /// Microphone loudness (RMS of a chunk, 0 to 1) as a 0 to 1 flame level. Quiet rooms read 0, normal speech about 0.5 to 0.8.
    package static func level(rms: Float) -> Double {
        let floor: Float = 0.012
        guard rms > floor else { return 0 }
        // Decibels against a loud-speech ceiling, so the flame moves with perceived loudness and not with raw amplitude.
        let db = 20 * log10(Double(rms))
        let low = 20 * log10(Double(floor)), high = -12.0
        return max(0, min(1, (db - low) / (high - low)))
    }
}

/// How long the capsule stays after a request ends.
package enum DesktopNoteDuration {
    /// Seconds the note stays. `followUpGrace` is the time an open follow-up microphone keeps it, or nil when there is none.
    package static func seconds(kind: DesktopAgentResult.Kind, offersSettings: Bool, modeOn: Bool, followUpGrace: Double? = nil) -> Double {
        if offersSettings { return 12 }
        if kind == .failed { return 8 }
        if modeOn { return 4 }
        return followUpGrace ?? 3.5
    }
}

/// Smooths the level so the flame rises quickly and falls slowly. Time is the audio time of the chunks, so a test drives it.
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

    /// Seconds the flame takes to fly `distance` points. Zero with Reduce Motion. Never waited for: the action runs meanwhile.
    package func flight(distance: Double) -> Double {
        guard flies else { return 0 }
        return min(0.45, max(0.18, 0.18 + distance / 2400))
    }
}

extension DesktopPresence {
    /// The pill's own modes, as the Mac controller keeps them.
    package enum Mode: Equatable { case listening, working, paused, asking, finished, failed }

    /// The presence for the controller's state. `step` is what the agent reported while it works.
    package static func derive(mode: Mode, starting: Bool, gotIt: Bool, step: DesktopPresence?, micOpen: Bool) -> DesktopPresence {
        switch mode {
        case .listening: return .listening
        case .working:
            if starting { return .activated }
            if gotIt { return .gotIt }
            return step ?? .onTheWay
        case .paused: return .paused
        case .asking: return .asking
        case .finished: return micOpen ? .anythingElse : .finished
        case .failed: return .failed
        }
    }
}
