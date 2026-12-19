import Foundation

/// Whether a drag did anything. The drag runner reports that the events were posted, not that the app accepted them, so afterwards the
/// service compares what it can see: the frame of the element the drag started on, and the grey prints of the screen before and after
/// around the start and the end point. A drag after which nothing changed is an error, never "done".
package enum DesktopDragCheck {
    package static let noEffectText = "drag had no effect: nothing moved at the start or the end point. Do not repeat this drag; try another way or tell the user it did not work."
    /// What every no-effect text starts with, so the loop can tell it from the other drag errors.
    package static let noEffectMarker = "drag had no effect"
    package static let movedText = "dragged; the picture changed at the end point."
    package static let movedStartText = "dragged; the picture changed at the start point."
    package static let elementMovedText = "dragged; the element moved."

    /// A cell changes when its grey value moves by this much. The pointer, a caret or video noise stay under it.
    package static let cellStep = 8
    /// An element frame changes when a side moves by more than this many points.
    package static let frameSlack = 1.0

    package enum Verdict: Equatable {
        /// Something moved. The text says what the model is told.
        case changed(String)
        case noEffect
        /// Nothing could be compared: no element frame and no usable prints.
        case unknown
    }

    /// `masked` are screen rects whose cells are left out (windows hidden for privacy, password fields), so a hidden window changing
    /// never counts. `display` is the display frame the prints cover.
    package static func judge(elementBefore: DesktopRect?, elementAfter: DesktopRect?, before: DesktopPixelPrint?, after: DesktopPixelPrint?,
                              display: DesktopRect, start: DesktopPoint, end: DesktopPoint, masked: [DesktopRect] = []) -> Verdict {
        var informative = false
        // An element frame that did not change proves nothing (a drop onto a field leaves the source where it was), so it can show a change
        // but never "no effect" alone. Only a comparison of two pictures can.
        if let elementBefore {
            if let elementAfter {
                if abs(elementAfter.x - elementBefore.x) > frameSlack || abs(elementAfter.y - elementBefore.y) > frameSlack
                    || abs(elementAfter.width - elementBefore.width) > frameSlack || abs(elementAfter.height - elementBefore.height) > frameSlack {
                    return .changed(elementMovedText)
                }
            } else {
                // The element is gone: the app rebuilt it, which is a change.
                return .changed(elementMovedText)
            }
        }
        if let before, let after, before.width == after.width, before.height == after.height, before.width > 0, before.height > 0,
           before.cells.count >= before.width * before.height, after.cells.count >= after.width * after.height, display.width > 0, display.height > 0 {
            informative = true
            func cell(of point: DesktopPoint) -> (Int, Int) {
                let column = Int((point.x - display.x) / display.width * Double(before.width))
                let row = Int((point.y - display.y) / display.height * Double(before.height))
                return (min(max(column, 0), before.width - 1), min(max(row, 0), before.height - 1))
            }
            func differs(around point: DesktopPoint) -> Bool {
                let (column, row) = cell(of: point)
                for r in max(0, row - 1)...min(before.height - 1, row + 1) {
                    for c in max(0, column - 1)...min(before.width - 1, column + 1) {
                        let centre = DesktopPoint(x: display.x + (Double(c) + 0.5) / Double(before.width) * display.width,
                                                  y: display.y + (Double(r) + 0.5) / Double(before.height) * display.height)
                        if masked.contains(where: { $0.contains(centre) }) { continue }
                        let index = r * before.width + c
                        if abs(Int(before.cells[index]) - Int(after.cells[index])) >= cellStep { return true }
                    }
                }
                return false
            }
            if differs(around: end) { return .changed(movedText) }
            if differs(around: start) { return .changed(movedStartText) }
        }
        return informative ? .noEffect : .unknown
    }
}
