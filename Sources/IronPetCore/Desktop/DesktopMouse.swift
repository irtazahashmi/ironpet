import Foundation

/// A point in screen coordinates: points, origin at the top-left of the main display, y growing down. Accessibility positions and
/// mouse events use the same space, so a position read from an element can be clicked as it is. A display left of or above the main
/// one has negative values, and a Retina display needs no scaling because both sides count points, not pixels.
package struct DesktopPoint: Equatable {
    package var x: Double
    package var y: Double
    package init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// An element's or window's frame in screen points (AXPosition plus AXSize).
package struct DesktopRect: Equatable {
    package var x: Double
    package var y: Double
    package var width: Double
    package var height: Double
    package init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    package var center: DesktopPoint { DesktopPoint(x: x + width / 2, y: y + height / 2) }

    package func contains(_ point: DesktopPoint) -> Bool {
        point.x >= x && point.x < x + width && point.y >= y && point.y < y + height
    }

    /// The screen point for a point given relative to this frame's top-left corner.
    package func screenPoint(x relativeX: Double, y relativeY: Double) -> DesktopPoint {
        DesktopPoint(x: x + relativeX, y: y + relativeY)
    }
}

package enum DesktopMouseButton: String {
    case left, right
}

/// One mouse event the Mac adapter posts to the system.
package struct DesktopMouseEvent: Equatable {
    package enum Phase: String { case move, down, up, drag }

    package var phase: Phase
    package var button: DesktopMouseButton
    /// 1 for a single click. A double click is two down and up pairs, the second with 2.
    package var clickState: Int
    package var flags: DesktopKeyFlags
    package var point: DesktopPoint
    /// Goes in the event's user-data field, so `DesktopInputGuard` can tell ironpet's events from the user's.
    package var marker: Int64
    /// How far the pointer moved since the previous event, in points. Apps that track a drag read these, not only the position.
    package var deltaX: Double
    package var deltaY: Double

    package init(phase: Phase, button: DesktopMouseButton, clickState: Int, flags: DesktopKeyFlags, point: DesktopPoint,
                 marker: Int64 = DesktopInputGuard.ownEventMarker, deltaX: Double = 0, deltaY: Double = 0) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.phase = phase
        self.button = button
        self.clickState = clickState
        self.flags = flags
        self.point = point
        self.marker = marker
    }
}

/// One scroll wheel event over a point. `vertical` is positive for up and `horizontal` positive for left, as the system counts them.
package struct DesktopScrollEvent: Equatable {
    package enum Unit: Equatable { case line, pixel }

    package var vertical: Int
    package var horizontal: Int
    package var unit: Unit
    package var flags: DesktopKeyFlags
    package var point: DesktopPoint
    package var marker: Int64

    package init(vertical: Int, horizontal: Int, unit: Unit, flags: DesktopKeyFlags = [], point: DesktopPoint,
                 marker: Int64 = DesktopInputGuard.ownEventMarker) {
        self.vertical = vertical
        self.horizontal = horizontal
        self.unit = unit
        self.flags = flags
        self.point = point
        self.marker = marker
    }

    /// Down is a negative first wheel, left a positive second wheel.
    package init(direction: DesktopScrollDirection, amount: Int, unit: Unit, flags: DesktopKeyFlags = [], at point: DesktopPoint) {
        let n = max(0, amount)
        switch direction {
        case .up: self.init(vertical: n, horizontal: 0, unit: unit, flags: flags, point: point)
        case .down: self.init(vertical: -n, horizontal: 0, unit: unit, flags: flags, point: point)
        case .left: self.init(vertical: 0, horizontal: n, unit: unit, flags: flags, point: point)
        case .right: self.init(vertical: 0, horizontal: -n, unit: unit, flags: flags, point: point)
        }
    }
}

package enum DesktopScrollDirection: String, CaseIterable {
    case up, down, left, right
}

/// Parsing and building of the mouse tools' input, free of any Mac framework.
package enum DesktopMouse {
    package static let defaultScrollLines = 3
    package static let maxScrollLines = 20

    package struct InputError: Error, Equatable {
        package var message: String
        package init(_ message: String) { self.message = message }
    }

    /// "left" or "right". Nil means left.
    package static func parseButton(_ raw: String?) -> Result<DesktopMouseButton, InputError> {
        guard let raw else { return .success(.left) }
        guard let button = DesktopMouseButton(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
            return .failure(InputError("\"\(raw)\" is not a button. Use left or right."))
        }
        return .success(button)
    }

    /// 1 or 2. Nil means 1.
    package static func parseCount(_ raw: Int?) -> Result<Int, InputError> {
        guard let raw else { return .success(1) }
        guard raw == 1 || raw == 2 else { return .failure(InputError("count is \(raw). Use 1 for a click or 2 for a double click.")) }
        return .success(raw)
    }

    /// Modifier names as an array or as one string joined by "+" or ",", such as "cmd+shift". The names are the ones `desktop_key` takes.
    package static func parseModifiers(_ raw: Any?) -> Result<(flags: DesktopKeyFlags, names: [String]), InputError> {
        var names: [String] = []
        if let list = raw as? [String] {
            names = list
        } else if let text = raw as? String {
            names = text.split(whereSeparator: { $0 == "+" || $0 == "," }).map(String.init)
        } else if raw != nil {
            return .failure(InputError("modifiers is a list such as [\"cmd\", \"shift\"], or text such as \"cmd+shift\"."))
        }
        switch DesktopKeys.parseModifiers(names) {
        case .success(let value): return .success(value)
        case .failure(let error): return .failure(InputError(error.message))
        }
    }

    package static func parseDirection(_ raw: String?) -> Result<DesktopScrollDirection, InputError> {
        guard let raw else { return .failure(InputError("direction is required: up, down, left or right.")) }
        guard let direction = DesktopScrollDirection(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
            return .failure(InputError("\"\(raw)\" is not a direction. Use up, down, left or right."))
        }
        return .success(direction)
    }

    /// Lines to scroll, kept between 1 and the cap.
    package static func scrollLines(_ raw: Int?) -> Int {
        max(1, min(raw ?? defaultScrollLines, maxScrollLines))
    }

    /// The events of one click: the pointer moves there, then each down and up pair of the click count.
    package static func events(button: DesktopMouseButton, count: Int, flags: DesktopKeyFlags, at point: DesktopPoint) -> [DesktopMouseEvent] {
        var list = [DesktopMouseEvent(phase: .move, button: button, clickState: 0, flags: flags, point: point)]
        for state in 1...max(1, count) {
            list.append(DesktopMouseEvent(phase: .down, button: button, clickState: state, flags: flags, point: point))
            list.append(DesktopMouseEvent(phase: .up, button: button, clickState: state, flags: flags, point: point))
        }
        return list
    }

    /// How long the button is held after the press, before the first drag point, and again on the last point before the release.
    package static let pressHold = 0.05
    package static let endHold = 0.05
    /// The distance between two drag points, in points.
    package static let spacing = 4.0
    /// A straight drag has at least this many points and at most `maxPoints`, shared over at most `moveBudget` seconds.
    package static let minPoints = 8
    package static let maxPoints = 37
    package static let moveBudget = 0.150
    package static let shortGap = 0.012
    package static let minGap = 0.004
    /// A freehand path joins its points every `spacing` points, `pathGap` seconds apart, up to `maxPathPoints` after joining.
    package static let pathGap = 0.008
    package static let maxPathPoints = 400
    /// The pause between a click's down and up, and between the two pairs of a double click (under the system double-click interval).
    package static let clickHold = 0.06
    package static let doubleClickGap = 0.12

    private static func dragEvent(_ phase: DesktopMouseEvent.Phase, _ point: DesktopPoint, from previous: DesktopPoint? = nil,
                                  flags: DesktopKeyFlags = [], dragClickState: Int = 1) -> DesktopMouseEvent {
        DesktopMouseEvent(phase: phase, button: .left, clickState: phase == .move ? 0 : (phase == .drag ? dragClickState : 1), flags: flags, point: point,
                          deltaX: previous.map { point.x - $0.x } ?? 0, deltaY: previous.map { point.y - $0.y } ?? 0)
    }

    /// The steps of one straight drag: the pointer moves to `start`, the button goes down and is held 50 ms, then `n` points follow, with
    /// `n = clamp(ceil(distance / 4), 8, 37)` and a gap of 150 ms shared between them (12 ms for a short drag, never under 4 ms), the last
    /// point is held 50 ms, and the button goes up. The move takes at most 150 ms and the whole drag at most 250 ms. Every drag event carries
    /// the step from the previous point as its delta, because many apps track a drag by the deltas.
    package static func dragPlan(from start: DesktopPoint, to end: DesktopPoint) -> [DesktopDragStep] {
        let length = ((end.x - start.x) * (end.x - start.x) + (end.y - start.y) * (end.y - start.y)).squareRoot()
        let count = min(maxPoints, max(minPoints, Int((length / spacing).rounded(.up))))
        let gap = max(minGap, min(shortGap, moveBudget / Double(count)))
        var points: [DesktopPoint] = []
        for step in 1...count {
            let t = Double(step) / Double(count)
            points.append(step == count ? end : DesktopPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
        }
        return plan(start: start, points: points, gap: gap)
    }

    /// The steps of a freehand drag through `route` (the start, the points the model gave, the end). Each segment is joined every 4
    /// points, 8 ms apart, with no smoothing and no hover. At most 400 points after joining: a longer route is spread to 400.
    package static func dragPlan(path route: [DesktopPoint]) -> [DesktopDragStep] {
        guard let start = route.first else { return [] }
        var joined: [DesktopPoint] = []
        for (a, b) in zip(route, route.dropFirst()) {
            let length = ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
            let count = max(1, Int((length / spacing).rounded(.up)))
            for step in 1...count {
                let t = Double(step) / Double(count)
                joined.append(step == count ? b : DesktopPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        if joined.isEmpty { joined = [start] }
        if joined.count > maxPathPoints {
            joined = (1...maxPathPoints).map { joined[min(joined.count - 1, Int((Double($0) / Double(maxPathPoints) * Double(joined.count)).rounded(.up)) - 1)] }
        }
        return plan(start: start, points: joined, gap: pathGap)
    }

    /// The steps of a drag through `points`: the move to `start` (waiting `movePause` before the press), the press held `hold`, a point
    /// every `gap`, the last held `lastHold`, the release. `flags` ride on every event and `dragClickState` is the click state of the
    /// dragged events. The experiments of `DesktopDragVariant` vary these; a normal drag uses the defaults.
    package static func plan(start: DesktopPoint, points: [DesktopPoint], gap: TimeInterval, hold: TimeInterval = pressHold,
                             lastHold: TimeInterval = endHold, movePause: TimeInterval = 0, flags: DesktopKeyFlags = [],
                             dragClickState: Int = 1) -> [DesktopDragStep] {
        var list = [DesktopDragStep(event: dragEvent(.move, start, flags: flags), pause: movePause),
                    DesktopDragStep(event: dragEvent(.down, start, flags: flags), pause: hold)]
        var previous = start
        for (index, point) in points.enumerated() {
            list.append(DesktopDragStep(event: dragEvent(.drag, point, from: previous, flags: flags, dragClickState: dragClickState),
                                        pause: index == points.count - 1 ? lastHold : gap))
            previous = point
        }
        list.append(DesktopDragStep(event: dragEvent(.up, previous, flags: flags), pause: 0))
        return list
    }

    /// The steps of a click: the move, then each down and up pair with the pauses a finger makes (60 ms down to up, 120 ms between pairs).
    package static func clickSteps(button: DesktopMouseButton, count: Int, flags: DesktopKeyFlags, at point: DesktopPoint) -> [DesktopDragStep] {
        let events = Self.events(button: button, count: count, flags: flags, at: point)
        return events.enumerated().map { index, event in
            switch event.phase {
            case .down: return DesktopDragStep(event: event, pause: clickHold)
            case .up: return DesktopDragStep(event: event, pause: index == events.count - 1 ? 0 : doubleClickGap)
            default: return DesktopDragStep(event: event, pause: 0)
            }
        }
    }

    /// How the log and the approval name a click: "click", "double click", "right click", "cmd+shift+click".
    package static func label(button: DesktopMouseButton, count: Int, modifiers: [String]) -> String {
        let kind = (count == 2 ? "double " : "") + (button == .right ? "right " : "") + "click"
        return modifiers.isEmpty ? kind : modifiers.joined(separator: "+") + "+" + kind
    }
}

/// One event of a drag and how long to wait after posting it.
package struct DesktopDragStep: Equatable {
    package var event: DesktopMouseEvent
    package var pause: TimeInterval
    package init(event: DesktopMouseEvent, pause: TimeInterval) {
        self.event = event
        self.pause = pause
    }
}

/// The real pointer. A drag goes through it, as system mouse events, because drag tracking in many apps follows the real pointer and
/// the window server's button state and ignores events posted to one process.
package protocol DesktopPointerDriver: AnyObject {
    /// Where the real pointer is now.
    func location() -> DesktopPoint?
    /// Posts one event to the system, tagged as ironpet's own so the input guard ignores it. False when it could not be posted.
    func post(_ event: DesktopMouseEvent) -> Bool
    /// Posts one scroll wheel event to the system, tagged as ironpet's own. False when it could not be posted.
    func scroll(_ event: DesktopScrollEvent) -> Bool
    /// Puts the pointer somewhere without sending any event.
    func warp(to point: DesktopPoint)
    func pause(_ seconds: TimeInterval)
    /// The display the point is on, for the log. Nil when none holds it.
    func display(at point: DesktopPoint) -> DesktopDisplay?
}

/// A click or a scroll through the real pointer: the pointer moves to the point, the events go to the system, and the pointer goes back
/// to where it was unless the user moved it in the meantime.
package enum DesktopPointerInput {
    /// The pause between the move and the first press, so the target sees the pointer arrive.
    package static let arrive = 0.03

    /// Whether the pointer is still where ironpet put it. The user moving it during the click means it stays where the user left it.
    private static func untouched(_ driver: DesktopPointerDriver, at point: DesktopPoint) -> Bool {
        guard let here = driver.location() else { return true }
        return abs(here.x - point.x) <= DesktopService.hoverSlack && abs(here.y - point.y) <= DesktopService.hoverSlack
    }

    private static func finish(_ driver: DesktopPointerDriver, at point: DesktopPoint, home: DesktopPoint?) {
        driver.pause(0.03)
        if let home, untouched(driver, at: point) { driver.warp(to: home) }
    }

    /// The events of a click: the move, then one down and up pair per count with the click state 1, 2.
    package static func clickEvents(button: DesktopMouseButton, count: Int, flags: DesktopKeyFlags, at point: DesktopPoint) -> [DesktopMouseEvent] {
        DesktopMouse.events(button: button, count: count, flags: flags, at: point)
    }

    /// False when an event could not be posted. The pointer goes back either way, and a pressed button is never left down.
    @discardableResult
    package static func click(button: DesktopMouseButton, count: Int, flags: DesktopKeyFlags, at point: DesktopPoint, home: DesktopPoint?,
                              driver: DesktopPointerDriver) -> Bool {
        var ok = true
        for step in DesktopMouse.clickSteps(button: button, count: count, flags: flags, at: point) {
            guard driver.post(step.event) else { ok = false; break }
            driver.pause(step.event.phase == .move ? arrive : step.pause)
        }
        finish(driver, at: point, home: home)
        return ok
    }

    @discardableResult
    package static func scroll(direction: DesktopScrollDirection, amount: Int, unit: DesktopScrollEvent.Unit, at point: DesktopPoint,
                               home: DesktopPoint?, driver: DesktopPointerDriver) -> Bool {
        var ok = driver.post(DesktopMouseEvent(phase: .move, button: .left, clickState: 0, flags: [], point: point))
        if ok {
            driver.pause(arrive)
            ok = driver.scroll(DesktopScrollEvent(direction: direction, amount: amount, unit: unit, at: point))
        }
        finish(driver, at: point, home: home)
        return ok
    }
}

/// A display as the drag log names it: an id, its frame in screen points and its scale (2 on Retina).
package struct DesktopDisplay: Equatable {
    package var id: UInt32
    package var frame: DesktopRect
    package var scale: Double
    package init(id: UInt32, frame: DesktopRect, scale: Double) {
        self.id = id
        self.frame = frame
        self.scale = scale
    }
}

/// What a played drag did, for the log: how it ended and when the button went down and up.
package struct DesktopDragReport: Equatable {
    package var outcome: DesktopDragOutcome
    package var downAt: Date?
    package var upAt: Date?
}

package enum DesktopDragOutcome: Equatable {
    case done
    /// `beforeDown` said no, so the button never went down.
    case refused
    case failed
    /// `shouldContinue` said no, so the drag stopped and the button was let go.
    case cancelled
}

package enum DesktopDragRunner {
    /// Plays `plan` through `driver`. `beforeDown` runs once, right before the button goes down, with the pointer already at the start.
    /// `shouldContinue` is asked before every step. Whatever ends the drag early, the button is let go, and the pointer goes back to
    /// where it was.
    /// `stepMoved` gets each step's point before it is posted, so the flame can follow. It is never called for the move back home.
    package static func run(_ plan: [DesktopDragStep], driver: DesktopPointerDriver, now: () -> Date = Date.init, beforeDown: () -> Bool,
                            shouldContinue: () -> Bool, stepMoved: (DesktopPoint) -> Void = { _ in }) -> DesktopDragReport {
        let home = driver.location()
        var down = false
        var downAt: Date?, upAt: Date?
        var last = plan.first?.event.point ?? DesktopPoint(x: 0, y: 0)
        func finish(_ outcome: DesktopDragOutcome) -> DesktopDragReport {
            if down {
                let up = DesktopMouseEvent(phase: .up, button: .left, clickState: 1, flags: [], point: last)
                if !driver.post(up) {
                    driver.pause(0.05)
                    _ = driver.post(up)
                }
                upAt = now()
            }
            driver.pause(0.05)
            if let home { driver.warp(to: home) }
            return DesktopDragReport(outcome: outcome, downAt: downAt, upAt: upAt)
        }
        for step in plan {
            if !shouldContinue() { return finish(.cancelled) }
            if step.event.phase == .down, !beforeDown() { return finish(.refused) }
            stepMoved(step.event.point)
            guard driver.post(step.event) else { return finish(.failed) }
            last = step.event.point
            if step.event.phase == .down { down = true; downAt = now() }
            if step.event.phase == .up { down = false; upAt = now() }
            driver.pause(step.pause)
        }
        return finish(.done)
    }
}

/// Turns a pixel of a window screenshot into a point on the screen. The screenshot shows the whole window, scaled by one factor, so a
/// pixel's share of the picture is its share of the window's frame. That holds on a Retina display (the picture has twice the points)
/// and on a display whose origin is not zero or is negative, because the frame carries the origin.
package struct DesktopShotMap: Equatable {
    package var pixelWidth: Double
    package var pixelHeight: Double
    /// The window's frame, in screen points, when the picture was taken.
    package var window: DesktopRect

    /// Nil when the picture does not have the window's proportions (more than 3 % off), so it is not a picture of that frame and a pixel
    /// could not be placed.
    package init?(pixelWidth: Double, pixelHeight: Double, window: DesktopRect) {
        guard pixelWidth > 0, pixelHeight > 0, window.width > 0, window.height > 0 else { return nil }
        let picture = pixelWidth / pixelHeight, frame = window.width / window.height
        guard abs(picture - frame) / frame <= 0.03 else { return nil }
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.window = window
    }

    /// Points from the window's top-left corner.
    package func windowPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        (x / pixelWidth * window.width, y / pixelHeight * window.height)
    }

    package func screenPoint(x: Double, y: Double) -> DesktopPoint {
        let relative = windowPoint(x: x, y: y)
        return window.screenPoint(x: relative.x, y: relative.y)
    }
}

/// What a click or drag landed on, when that is a container and not the control or item the model meant. A calendar app's week view gave
/// "list Tuesday" under seven clicks, and the model repeated the same pixel each time.
package enum DesktopLanding {
    static let containers: Set<String> = ["list", "group", "scrollarea", "splitgroup", "window", "table", "outline", "webarea", "toolbar", "tabgroup", "unknown", "layoutarea"]

    /// Nil when the element is a control or an item, or nothing is known about it.
    package static func note(role: String, name: String, found: Bool) -> String? {
        guard found else { return nil }
        var kind = role.lowercased()
        if kind.hasPrefix("ax") { kind.removeFirst(2) }
        guard containers.contains(kind) else { return nil }
        let shown = name.isEmpty ? kind : "\(kind) \"\(name)\""
        return "It landed on a \(shown), a container, and not on a control or an item, so it probably missed what you meant. Do not repeat the same pixel. Take a new screenshot, or read the window and use the element id."
    }
}

/// The picture of a window must be the window and nothing else, or a pixel of it cannot be placed on the screen.
package enum DesktopShotFill {
    /// The pixels to ask the capture for: the window's content in points times `SCContentFilter.pointPixelScale`. A fixed 2 on a display
    /// with scale 1 drew the window in the top-left quarter of the picture.
    package static func pixelSize(contentWidth: Double, contentHeight: Double, pointPixelScale: Double) -> (width: Int, height: Int) {
        let scale = pointPixelScale > 0 ? pointPixelScale : 1
        return (max(1, Int((contentWidth * scale).rounded())), max(1, Int((contentHeight * scale).rounded())))
    }

    /// Whether the captured picture has the size that was asked for (the window's content in points times the scale). A picture of another
    /// size has margins or was resampled, and an opaque blank margin passes the transparency check, so the size is checked too. One percent
    /// or 2 pixels of rounding is allowed.
    package static func sizeMatches(expected: (width: Int, height: Int), actual: (width: Int, height: Int)) -> Bool {
        guard expected.width > 0, expected.height > 0, actual.width > 0, actual.height > 0 else { return false }
        func close(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= max(2, Int(Double(max(a, b)) * 0.01)) }
        return close(expected.width, actual.width) && close(expected.height, actual.height)
    }

    /// Whether the content covers the picture. `opaque` tells for a cell of a 16 by 16 grid over the picture whether it holds window
    /// pixels. A picture the window fills only in its top-left corner has about a quarter of the cells, so it is refused.
    package static func fills(opaque: (_ column: Int, _ row: Int) -> Bool) -> Bool {
        var count = 0
        for row in 0..<16 { for column in 0..<16 where opaque(column, row) { count += 1 } }
        return Double(count) / 256 >= 0.9
    }

    /// The same check for a picture of `width` by `height` pixels whose window pixels are reported by `isOpaque(x, y)`.
    package static func fills(width: Int, height: Int, isOpaque: (Int, Int) -> Bool) -> Bool {
        guard width > 0, height > 0 else { return false }
        return fills { column, row in isOpaque(min(width - 1, (column * 2 + 1) * width / 32), min(height - 1, (row * 2 + 1) * height / 32)) }
    }
}
