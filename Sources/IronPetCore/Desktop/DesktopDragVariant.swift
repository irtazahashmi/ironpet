import Foundation

/// One way of sending a drag, for the experiment behind "Try drag variants..." in the Helper log. Calendar ignored a drag that other
/// apps accepted, so the cause is found by sending the same drag twelve ways, each changing one thing (or the combination at the end)
/// of what ironpet sends today, and looking at which one moves the event. The variants are about the sequence and the timing of the
/// events and about how they are built. Every event already goes to the HID tap, so the tap is not a variable.
package struct DesktopDragVariant: Equatable {
    /// Where the events come from. `privateState` is the default of a drag (the events are the app's alone, no suppression interval).
    /// `combinedSession` merges with the user's own button and key state, with the system's default suppression interval.
    package enum Source: String, Equatable { case privateState, combinedSession }

    /// How the moves between the press and the release are spaced.
    package enum Timing: String, Equatable {
        /// The default: `DesktopMouse.dragPlan`, 8 to 37 points 4 ms to 12 ms apart, at most 250 ms in all.
        case freefall
        /// A point every 4 points however long the drag, the move still at most 150 ms (so the gap can fall under 4 ms).
        case steady
        /// Press, 30 ms, 20 drags over 500 ms, the last held 50 ms.
        case cua
        /// The slow timing of an earlier build: hold 0.30 s, a first step of 6 points, 32 moves over 0.60 s, hold 0.15 s at the end.
        case slow
    }

    package var number: Int
    package var name: String
    package var source: Source
    package var timing: Timing
    /// How long the pointer rests on the start before the press, in seconds.
    package var hover: TimeInterval
    /// Sets the non-coalesced flag bit (0x100) on every event.
    package var nonCoalesced: Bool
    /// An AXPress on the element under the start, then this wait, before the drag. Zero sends no AXPress.
    package var waitAfterAXPress: TimeInterval
    /// A click on the start, then 0.5 s, before the drag.
    package var selectFirst: Bool
    /// Presses on the centre of the element under the start instead of the point that was asked for. The end moves by the same offset,
    /// so the element lands where the drag meant to put it.
    package var blockCentre: Bool
    /// The click state of the dragged events: 1 as today, or 0.
    package var dragClickState: Int

    package init(number: Int, name: String, source: Source = .privateState, timing: Timing = .freefall, hover: TimeInterval = 0,
                 nonCoalesced: Bool = false, waitAfterAXPress: TimeInterval = 0, selectFirst: Bool = false, blockCentre: Bool = false,
                 dragClickState: Int = 1) {
        self.number = number
        self.name = name
        self.source = source
        self.timing = timing
        self.hover = hover
        self.nonCoalesced = nonCoalesced
        self.waitAfterAXPress = waitAfterAXPress
        self.selectFirst = selectFirst
        self.blockCentre = blockCentre
        self.dragClickState = dragClickState
    }

    /// How long the pause after the select-first click is.
    package static let selectWait = 0.5

    /// The 12 variants, in the order they run. The first is today's default, so the one that works points at the cause.
    package static let experiments: [DesktopDragVariant] = [
        DesktopDragVariant(number: 1, name: "default timing"),
        DesktopDragVariant(number: 2, name: "combined session source", source: .combinedSession),
        DesktopDragVariant(number: 3, name: "press, 30 ms, 20 drags over 500 ms", timing: .cua),
        DesktopDragVariant(number: 4, name: "non-coalesced flag bit", nonCoalesced: true),
        DesktopDragVariant(number: 5, name: "a point every 4 points", timing: .steady),
        DesktopDragVariant(number: 6, name: "hover 0.2 s before the press", hover: 0.2),
        DesktopDragVariant(number: 7, name: "0.3 s wait after an AXPress", waitAfterAXPress: 0.3),
        DesktopDragVariant(number: 8, name: "select first, then drag", selectFirst: true),
        DesktopDragVariant(number: 9, name: "press on the block centre", blockCentre: true),
        DesktopDragVariant(number: 10, name: "click state 0 on dragged events", dragClickState: 0),
        DesktopDragVariant(number: 11, name: "slow timing", source: .combinedSession, timing: .slow),
        DesktopDragVariant(number: 12, name: "slow timing, hover 0.5 s, flag bit, block centre", source: .combinedSession, timing: .slow, hover: 0.5,
                           nonCoalesced: true, blockCentre: true),
    ]

    /// What one try does, as the runner plays it.
    package struct Plan: Equatable {
        /// A click on this point before the drag (select first). Nil sends none.
        package var selectAt: DesktopPoint?
        /// An AXPress on the element under this point, then `pressWait`. Nil sends none.
        package var pressAt: DesktopPoint?
        package var pressWait: TimeInterval
        package var source: Source
        /// The point the button goes down on, and the point it comes up on.
        package var start: DesktopPoint
        package var end: DesktopPoint
        /// The move to the start, the press, the drag events and the release.
        package var steps: [DesktopDragStep]
    }

    /// The plan of this variant for a drag from `start` to `end`. `centre` is the centre of the element under `start`, when it is known.
    package func plan(from start: DesktopPoint, to end: DesktopPoint, centre: DesktopPoint? = nil) -> Plan {
        var from = start, to = end
        if blockCentre, let centre {
            from = centre
            to = DesktopPoint(x: end.x + (centre.x - start.x), y: end.y + (centre.y - start.y))
        }
        let flags: DesktopKeyFlags = nonCoalesced ? [.nonCoalesced] : []
        let steps: [DesktopDragStep]
        switch timing {
        case .freefall:
            let basic = DesktopMouse.dragPlan(from: from, to: to)
            steps = Self.rebuilt(basic, hover: hover, flags: flags, dragClickState: dragClickState)
        case .steady:
            let length = Self.length(from, to)
            let count = min(200, max(DesktopMouse.minPoints, Int((length / DesktopMouse.spacing).rounded(.up))))
            let points = Self.line(from, to, count: count)
            steps = DesktopMouse.plan(start: from, points: points, gap: DesktopMouse.moveBudget / Double(count), movePause: hover, flags: flags,
                                      dragClickState: dragClickState)
        case .cua:
            let count = 20
            steps = DesktopMouse.plan(start: from, points: Self.line(from, to, count: count), gap: 0.5 / Double(count), hold: 0.03, lastHold: 0.05,
                                      movePause: hover, flags: flags, dragClickState: dragClickState)
        case .slow:
            let length = Self.length(from, to)
            let first = length <= 6 ? to : DesktopPoint(x: from.x + (to.x - from.x) / length * 6, y: from.y + (to.y - from.y) / length * 6)
            var points = [first]
            for step in 1...32 {
                let t = Double(step) / 32
                points.append(step == 32 ? to : DesktopPoint(x: first.x + (to.x - first.x) * t, y: first.y + (to.y - first.y) * t))
            }
            steps = DesktopMouse.plan(start: from, points: points, gap: 0.6 / 32, hold: 0.30, lastHold: 0.15, movePause: hover > 0 ? hover : 0.03,
                                      flags: flags, dragClickState: dragClickState)
        }
        return Plan(selectAt: selectFirst ? from : nil, pressAt: waitAfterAXPress > 0 ? from : nil, pressWait: waitAfterAXPress, source: source,
                    start: from, end: to, steps: steps)
    }

    /// The default plan with the variant's flags, click state and hover applied to its events.
    private static func rebuilt(_ basic: [DesktopDragStep], hover: TimeInterval, flags: DesktopKeyFlags, dragClickState: Int) -> [DesktopDragStep] {
        basic.enumerated().map { index, step in
            var step = step
            step.event.flags = flags
            if step.event.phase == .drag { step.event.clickState = dragClickState }
            if index == 0, hover > 0 { step.pause = hover }
            return step
        }
    }

    private static func length(_ a: DesktopPoint, _ b: DesktopPoint) -> Double {
        ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
    }

    private static func line(_ a: DesktopPoint, _ b: DesktopPoint, count: Int) -> [DesktopPoint] {
        (1...count).map { step in
            let t = Double(step) / Double(count)
            return step == count ? b : DesktopPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
    }

    /// The question asked before the experiment runs, naming what it will do to the real pointer.
    package static func question(app: String, from: DesktopPoint, to: DesktopPoint) -> String {
        "Try \(experiments.count) ways to drag in \(app) from (\(Int(from.x.rounded())), \(Int(from.y.rounded()))) to (\(Int(to.x.rounded())), \(Int(to.y.rounded())))? Each try moves the real pointer. Use a test event; a try that works moves it."
    }
}
