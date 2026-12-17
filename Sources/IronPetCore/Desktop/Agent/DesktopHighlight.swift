import Foundation

/// What the overlay draws for the element the agent is about to act on: a glowing outline that fits its frame with a small dark label,
/// or a ring at a point when the frame is unknown (a click by pixel, a canvas app). A click adds a ripple and sparks, typing adds a
/// caret, a drag adds dashed outlines at the start and the drop place.
package struct DesktopHighlight: Equatable {
    package enum Shape: Equatable {
        case outline(DesktopRect)
        case ring(DesktopPoint)

        package var center: DesktopPoint {
            switch self {
            case .outline(let rect): return rect.center
            case .ring(let point): return point
            }
        }
    }

    package enum Effect: Equatable { case none, click, typing, drag }

    package var shape: Shape
    package var label: String
    package var effect: Effect
    /// The dashed outline of a drag's drop place.
    package var drop: Shape?
    /// Where the flying flame lands: the element's centre, or for a field the corner where the text starts.
    package var landing: DesktopPoint

    package init(shape: Shape, label: String, effect: Effect, drop: Shape? = nil, landing: DesktopPoint) {
        self.shape = shape
        self.label = label
        self.effect = effect
        self.drop = drop
        self.landing = landing
    }
}

package enum DesktopHighlightPlan {
    /// The plan for one action. `frame` is the element's frame, `point` its centre or the clicked pixel. `dropFrame` and `dropPoint` are the
    /// end of a drag. Nil when there is nothing to show (a key press, a wait).
    package static func plan(call: DesktopToolCall, target: DesktopTarget, frame: DesktopRect?, dropFrame: DesktopRect? = nil, dropPoint: DesktopPoint? = nil) -> DesktopHighlight? {
        let effect: DesktopHighlight.Effect
        switch call.name {
        case "press", "click", "click_at", "focus", "show_menu": effect = .click
        case "hover", "read_text": effect = .none
        case "set_value", "type_text", "edit_text": effect = .typing
        case "drag": effect = .drag
        case "scroll": effect = .none
        default: return nil
        }
        let shape: DesktopHighlight.Shape
        if let frame {
            shape = .outline(frame)
        } else if let point = target.point {
            shape = .ring(point)
        } else {
            return nil
        }
        // A password field's name or value is never shown: the label is generic.
        let label = DesktopStepTitle.label(for: call, element: target.label, secure: target.secure)
        var drop: DesktopHighlight.Shape?
        if effect == .drag {
            if let dropFrame { drop = .outline(dropFrame) } else if let dropPoint { drop = .ring(dropPoint) }
        }
        return DesktopHighlight(shape: shape, label: label, effect: effect, drop: drop, landing: landing(effect: effect, shape: shape))
    }

    /// Typing rests at the corner where the text starts (the caret position is not known), everything else at the centre.
    static func landing(effect: DesktopHighlight.Effect, shape: DesktopHighlight.Shape) -> DesktopPoint {
        guard effect == .typing, case .outline(let rect) = shape else { return shape.center }
        return DesktopPoint(x: rect.x + min(14, rect.width / 2), y: rect.y + rect.height / 2)
    }

    /// What the outline does after the element moved or went away.
    package enum Follow: Equatable { case stay, move(DesktopRect), gone }

    package static func follow(shown: DesktopRect, now: DesktopRect?) -> Follow {
        guard let now, now.width > 0, now.height > 0 else { return .gone }
        return now == shown ? .stay : .move(now)
    }
}

extension DesktopStepTitle {
    /// The small label by the outline: the step title for an element action, a generic one for a password field.
    package static func label(for call: DesktopToolCall, element: String, secure: Bool) -> String {
        title(for: call, label: element, secure: secure)
    }
}

/// The flame that flies from the lantern to each target and back, as steps. The animation never gates an action: the flame catches up
/// or skips ahead, so these are drawn while the action runs.
package enum DesktopFlight {
    package enum Step: Equatable {
        case fly(to: DesktopPoint)
        case ripple(at: DesktopPoint)
        case type(at: DesktopPoint)
        case drag(from: DesktopPoint, to: DesktopPoint)
        case returnHome
    }

    package static func sequence(for highlight: DesktopHighlight) -> [Step] {
        var steps: [Step] = [.fly(to: highlight.landing)]
        switch highlight.effect {
        case .click: steps.append(.ripple(at: highlight.landing))
        case .typing: steps.append(.type(at: highlight.landing))
        case .drag:
            if let drop = highlight.drop { steps.append(.drag(from: highlight.landing, to: drop.center)) }
        case .none: break
        }
        steps.append(.returnHome)
        return steps
    }
}
