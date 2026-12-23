import Foundation

/// The last drag that had no effect: what "Try drag variants..." tries again.
package struct DesktopDragVariantTarget: Equatable {
    package var appName: String
    package var start: DesktopPoint
    package var end: DesktopPoint
    /// The centre of the element the drag started on, when it was known.
    package var centre: DesktopPoint?

    package init(appName: String, start: DesktopPoint, end: DesktopPoint, centre: DesktopPoint? = nil) {
        self.appName = appName
        self.start = start
        self.end = end
        self.centre = centre
    }
}

/// How one try ended.
package struct DesktopDragVariantResult: Equatable {
    package enum Outcome: String, Equatable { case moved, noEffect, cannotTell, failed, stopped }

    package var number: Int
    package var name: String
    package var outcome: Outcome

    package init(number: Int, name: String, outcome: Outcome) {
        self.number = number
        self.name = name
        self.outcome = outcome
    }

    /// The Helper log line: "Drag variant 4 (non-coalesced flag bit): moved".
    package var line: String {
        let words: String
        switch outcome {
        case .moved: words = "moved"
        case .noEffect: words = "no effect"
        case .cannotTell: words = "could not tell"
        case .failed: words = "the events could not be sent"
        case .stopped: words = "stopped"
        }
        return "Drag variant \(number) (\(name)): \(words)"
    }
}

/// The JSON saved next to the after frame of one try.
package struct DesktopDragVariantRecord: Codable, Equatable {
    package var number: Int
    package var name: String
    package var source: String
    package var timing: String
    package var hover: Double
    package var nonCoalesced: Bool
    package var waitAfterAXPress: Double
    package var selectFirst: Bool
    package var blockCentre: Bool
    package var dragClickState: Int
    package var startX: Double
    package var startY: Double
    package var endX: Double
    package var endY: Double
    package var verdict: String
    package var changedShare: Double?
    package var changedPixels: Int?
    package var visibleShare: Double?
}

/// What a try needs from the Mac. The service fills it with the real pointer, Accessibility and the screen feed, the tests with fakes.
package struct DesktopDragVariantHooks {
    /// The pointer that posts events built from `source`. Nil when this Mac cannot.
    package var pointer: (DesktopDragVariant.Source) -> DesktopPointerDriver?
    /// An AXPress on the element under the point. False when there is none or it refused.
    package var press: (DesktopPoint) -> Bool
    /// The pixels of `rect` as they are now.
    package var crop: (DesktopRect) -> DesktopCrop?
    /// Saves the picture around the drag as `<name>.png`.
    package var savePicture: (String) -> Void
    /// Saves a JSON next to it as `<name>.json`.
    package var saveJSON: (String, Data) -> Void
    package var log: (String) -> Void
    package var cancelled: () -> Bool
    /// False when the drag may not start (the app lost the front, for one).
    package var mayStart: () -> Bool
    package var now: () -> Date
    package var wait: (TimeInterval) -> Void

    package init(pointer: @escaping (DesktopDragVariant.Source) -> DesktopPointerDriver?, press: @escaping (DesktopPoint) -> Bool,
                 crop: @escaping (DesktopRect) -> DesktopCrop?, savePicture: @escaping (String) -> Void,
                 saveJSON: @escaping (String, Data) -> Void, log: @escaping (String) -> Void, cancelled: @escaping () -> Bool,
                 mayStart: @escaping () -> Bool = { true }, now: @escaping () -> Date = Date.init, wait: @escaping (TimeInterval) -> Void) {
        self.pointer = pointer
        self.press = press
        self.crop = crop
        self.savePicture = savePicture
        self.saveJSON = saveJSON
        self.log = log
        self.cancelled = cancelled
        self.mayStart = mayStart
        self.now = now
        self.wait = wait
    }
}

/// Plays the variants of `DesktopDragVariant.experiments` one after the other on the same drag and stops at the first that moves
/// something, so a test event is moved once. Before each try it saves a picture, after it waits 0.5 s and saves another with a JSON
/// of the variant and what the comparison measured.
package enum DesktopDragVariantRunner {
    /// How long the screen gets to settle after the release before the picture is taken.
    package static let settle = 0.5

    @discardableResult
    package static func run(_ target: DesktopDragVariantTarget, caseName: String, hooks: DesktopDragVariantHooks,
                            variants: [DesktopDragVariant] = DesktopDragVariant.experiments) -> [DesktopDragVariantResult] {
        var results: [DesktopDragVariantResult] = []
        for variant in variants {
            if hooks.cancelled() {
                results.append(DesktopDragVariantResult(number: variant.number, name: variant.name, outcome: .stopped))
                hooks.log("Drag variants stopped before variant \(variant.number).")
                break
            }
            let plan = variant.plan(from: target.start, to: target.end, centre: target.centre)
            let stem = "\(caseName)-\(variant.number)"
            let box = DesktopDragCheck.box(of: [target.start, target.end, plan.start, plan.end])
            func finish(_ outcome: DesktopDragVariantResult.Outcome) -> DesktopDragVariantResult {
                let result = DesktopDragVariantResult(number: variant.number, name: variant.name, outcome: outcome)
                hooks.log(result.line)
                return result
            }
            guard let driver = hooks.pointer(plan.source), let box else {
                results.append(finish(.failed))
                break
            }
            hooks.savePicture("\(stem)-before")
            // The steps before the drag: a click on the start, an AXPress, each followed by a wait.
            if let point = plan.selectAt {
                for step in DesktopMouse.clickSteps(button: .left, count: 1, flags: [], at: point) {
                    _ = driver.post(step.event)
                    driver.pause(step.event.phase == .move ? DesktopPointerInput.arrive : step.pause)
                }
                hooks.wait(DesktopDragVariant.selectWait)
            }
            if let point = plan.pressAt {
                if !hooks.press(point) { hooks.log("Drag variant \(variant.number): nothing to press at the start, the wait still applies.") }
                hooks.wait(plan.pressWait)
            }
            var before: DesktopCrop?
            let report = DesktopDragRunner.run(plan.steps, driver: driver, now: hooks.now, beforeDown: {
                guard hooks.mayStart() else { return false }
                before = hooks.crop(box)
                return true
            }, shouldContinue: { !hooks.cancelled() })
            switch report.outcome {
            case .failed, .refused:
                results.append(finish(.failed))
                return results
            case .cancelled:
                results.append(finish(.stopped))
                return results
            case .done: break
            }
            hooks.wait(settle)
            let after = hooks.crop(box)
            hooks.savePicture("\(stem)-after")
            let fresh = (before.map { b in report.downAt.map { b.capturedAt <= $0 } ?? false } ?? false)
                && (after.map { a in report.upAt.map { a.capturedAt >= $0 } ?? false } ?? false)
            let (verdict, measure) = DesktopDragCheck.verdict(elementBefore: nil, elementAfter: nil, before: before, after: after, box: box,
                                                              masked: [], covered: [], fresh: fresh)
            let outcome: DesktopDragVariantResult.Outcome
            let verdictText: String
            switch verdict {
            case .changed: outcome = .moved; verdictText = "changed"
            case .noEffect: outcome = .noEffect; verdictText = "no effect"
            case .cannotTell: outcome = .cannotTell; verdictText = "cannot tell"
            }
            let record = DesktopDragVariantRecord(number: variant.number, name: variant.name, source: variant.source.rawValue, timing: variant.timing.rawValue,
                                                  hover: variant.hover, nonCoalesced: variant.nonCoalesced, waitAfterAXPress: variant.waitAfterAXPress,
                                                  selectFirst: variant.selectFirst, blockCentre: variant.blockCentre, dragClickState: variant.dragClickState,
                                                  startX: plan.start.x, startY: plan.start.y, endX: plan.end.x, endY: plan.end.y, verdict: verdictText,
                                                  changedShare: measure?.changedShare, changedPixels: measure?.changedPixels, visibleShare: measure?.visibleShare)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(record) { hooks.saveJSON("\(stem)-after", data) }
            results.append(finish(outcome))
            if outcome == .moved { break }
        }
        return results
    }
}
