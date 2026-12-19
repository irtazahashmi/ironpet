import Foundation

/// Whether a drag did anything. The drag runner reports that the events were posted, not that the app accepted them, so afterwards the
/// service compares what it can see: the frame of the element the drag started on, and two captures of the drag's whole path box (the
/// box around every point of the drag, grown by 24 points) at the screen's own resolution, one just before the press and one after the
/// picture settled. A canvas stroke, an ellipse or a freehand line anywhere in the box counts, not only a change at the two ends.
///
/// Three answers. `changed`: something in the box differs. `noEffect`: nothing differs, both captures are fresh and the box is at least
/// 90 % visible. `cannotTell`: everything else (a stale or missing capture, a box mostly hidden or covered). `cannotTell` is never "no
/// effect", and "no effect" is never done.
package enum DesktopDragCheck {
    package static let noEffectText = "drag had no effect: nothing moved at the start or the end point. Do not repeat this drag; try another way or tell the user it did not work."
    /// What every no-effect text starts with, so the loop can tell it from the other drag errors.
    package static let noEffectMarker = "drag had no effect"
    package static let changedText = "The drag changed the picture along its path. Look at the picture to check it is what you meant."
    package static let cannotTellText = "ironpet could not tell whether the drag did anything. Look at the picture and decide."
    package static let elementMovedText = "The drag moved the element. Look at the picture to check it is what you meant."

    /// An element frame changes when a side moves by more than this many points.
    package static let frameSlack = 1.0
    /// How far the box reaches past the drag's points, in points.
    package static let grow = 24.0
    /// A pixel changed when one of its channels moved by this much.
    package static let channelStep = 24
    /// The drag changed something when this share of the box's pixels, and at least `minPixels` of them, changed.
    package static let minShare = 0.002
    package static let minPixels = 30
    /// `noEffect` needs this share of the box to be visible (not blanked, covered or off the display).
    package static let minVisible = 0.9
    /// The settle after the release: one capture every `settleStep`, up to `settleCap` seconds.
    package static let settleStep = 0.1
    package static let settleCap = 1.0

    package enum Verdict: Equatable {
        /// Something moved. The text says what the model is told.
        case changed(String)
        case noEffect
        /// Nothing could be compared well enough to say.
        case cannotTell
    }

    /// What the check measured, for the saved frame.
    package struct Measure: Equatable {
        package var changedShare: Double
        package var changedPixels: Int
        package var visibleShare: Double
        package var fresh: Bool
    }

    /// The box of a drag: the bounding box of its points, grown by `grow`.
    package static func box(of points: [DesktopPoint]) -> DesktopRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points { minX = min(minX, point.x); maxX = max(maxX, point.x); minY = min(minY, point.y); maxY = max(maxY, point.y) }
        return DesktopRect(x: minX - grow, y: minY - grow, width: maxX - minX + 2 * grow, height: maxY - minY + 2 * grow)
    }

    /// Counts the pixels that changed between two crops of one box, and the share of the box that could be seen. `masked` and `covered`
    /// are rects in global points whose pixels are left out of both counts.
    package static func measure(before: DesktopCrop, after: DesktopCrop, box: DesktopRect, masked: [DesktopRect], covered: [DesktopRect], fresh: Bool) -> Measure? {
        guard before.isValid, after.isValid, before.width == after.width, before.height == after.height, before.rect == after.rect,
              box.width > 0, box.height > 0, before.rect.width > 0, before.rect.height > 0 else { return nil }
        let hidden = masked + covered
        let pixelWidth = Double(before.width) / before.rect.width, pixelHeight = Double(before.height) / before.rect.height
        var visible = 0, changed = 0
        for row in 0..<before.height {
            let y = before.rect.y + (Double(row) + 0.5) / pixelHeight
            // Rects that reach this row, so the inner loop tests few.
            let rects = hidden.filter { y >= $0.y && y < $0.y + $0.height }
            for column in 0..<before.width {
                if !rects.isEmpty {
                    let x = before.rect.x + (Double(column) + 0.5) / pixelWidth
                    if rects.contains(where: { x >= $0.x && x < $0.x + $0.width }) { continue }
                }
                visible += 1
                let index = (row * before.width + column) * 4
                if abs(Int(before.pixels[index]) - Int(after.pixels[index])) >= channelStep
                    || abs(Int(before.pixels[index + 1]) - Int(after.pixels[index + 1])) >= channelStep
                    || abs(Int(before.pixels[index + 2]) - Int(after.pixels[index + 2])) >= channelStep { changed += 1 }
            }
        }
        // The box may reach past the display: those pixels were never captured, so they count as not visible.
        let boxPixels = max(1.0, box.width * pixelWidth * box.height * pixelHeight)
        return Measure(changedShare: Double(changed) / boxPixels, changedPixels: changed, visibleShare: min(1, Double(visible) / boxPixels), fresh: fresh)
    }

    /// Whether the two crops differ in enough pixels to count as a change.
    package static func differs(_ a: DesktopCrop, _ b: DesktopCrop, box: DesktopRect, masked: [DesktopRect] = [], covered: [DesktopRect] = []) -> Bool {
        guard let m = measure(before: a, after: b, box: box, masked: masked, covered: covered, fresh: true) else { return false }
        return m.changedPixels >= minPixels && m.changedShare >= minShare
    }

    /// `fresh` is true when the after capture was taken after the button went up and the before capture was taken before it went down.
    package static func judge(elementBefore: DesktopRect? = nil, elementAfter: DesktopRect? = nil, before: DesktopCrop?, after: DesktopCrop?,
                              box: DesktopRect, masked: [DesktopRect] = [], covered: [DesktopRect] = [], fresh: Bool) -> Verdict {
        verdict(elementBefore: elementBefore, elementAfter: elementAfter, before: before, after: after, box: box, masked: masked, covered: covered, fresh: fresh).0
    }

    package static func verdict(elementBefore: DesktopRect?, elementAfter: DesktopRect?, before: DesktopCrop?, after: DesktopCrop?, box: DesktopRect,
                                masked: [DesktopRect], covered: [DesktopRect], fresh: Bool) -> (Verdict, Measure?) {
        // An element frame that did not change proves nothing (a drop onto a field leaves the source where it was), so it can show a change
        // but never "no effect" alone. Only a comparison of two pictures can.
        if let elementBefore {
            if let elementAfter {
                if abs(elementAfter.x - elementBefore.x) > frameSlack || abs(elementAfter.y - elementBefore.y) > frameSlack
                    || abs(elementAfter.width - elementBefore.width) > frameSlack || abs(elementAfter.height - elementBefore.height) > frameSlack {
                    return (.changed(elementMovedText), nil)
                }
            } else {
                // The element is gone: the app rebuilt it, which is a change.
                return (.changed(elementMovedText), nil)
            }
        }
        guard let before, let after, let m = measure(before: before, after: after, box: box, masked: masked, covered: covered, fresh: fresh) else {
            return (.cannotTell, nil)
        }
        if m.changedPixels >= minPixels, m.changedShare >= minShare { return (.changed(changedText), m) }
        if fresh, m.visibleShare >= minVisible { return (.noEffect, m) }
        return (.cannotTell, m)
    }
}
