import XCTest
@testable import IronPetCore

/// The voice agent without a window (S2): a request goes in, the views come out in the order the Swift app's avatar shows them.
@MainActor
final class DesktopAgentRunnerTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var runner: DesktopAgentRunner!
    private var provider: FakeProvider?
    private var views: [DesktopAgentView] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        runner = DesktopAgentRunner(agent: agent, config: { Config() })
        // The answer timeout never fires, and every other wait ends at once.
        runner.sleeper = { seconds in
            if seconds >= DesktopAgentRunner.answerTimeout { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        }
        runner.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        runner.onChange = { [unowned self] view in views.append(view) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done(_ summary: String = "Finished.") -> DesktopToolCall { call("done", ["summary": summary]) }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// The distinct (mode, look) pairs in the order they were published.
    private var order: [String] {
        var seen: [String] = []
        for view in views {
            let item = "\(view.mode.rawValue)/\(view.look.rawValue)"
            if seen.last != item { seen.append(item) }
        }
        return seen
    }

    func testARecordedRequestRunsAsksOnTheCardAndEndsInTheDoneLook() async throws {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done("Cancelled the review.")]])
        let task = try XCTUnwrap(runner.start(clip: Data("cancel the review".utf8), mime: "audio/wav"))
        XCTAssertEqual(runner.view.mode, .working)
        XCTAssertEqual(runner.view.title, "Got it…")
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        let card = try XCTUnwrap(runner.view.card)
        XCTAssertEqual(card.kind, "approval")
        XCTAssertEqual(card.buttons.map { $0["role"] }, ["yes", "no"])
        XCTAssertEqual(runner.view.look, .asking)
        XCTAssertTrue(screen.performed.isEmpty, "nothing runs before the answer")

        runner.approve()
        await task.value
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
        XCTAssertNil(runner.view.card?.kind == "approval" ? runner.view.card : nil)
        XCTAssertEqual(order.first, "working/gotIt")
        let asking = try XCTUnwrap(order.firstIndex(of: "asking/asking"))
        let finished = try XCTUnwrap(order.firstIndex { $0.hasPrefix("finished/") })
        XCTAssertLessThan(asking, finished, "the question comes before the end: \(order)")
        XCTAssertTrue(order.indices.contains(where: { $0 < asking && order[$0].hasPrefix("working/") }), "\(order)")
        XCTAssertEqual(runner.view.mode, .idle, "the helper goes back into the pet: \(order)")
        XCTAssertEqual(runner.view.look, .off)
        XCTAssertEqual(views.map(\.revision), Array(1...views.count), "every change has the next revision")
    }

    func testWithShowStatusLabelOffNoLabelShowsWhileATaskRunsAndTheCardStill() async throws {
        var config = Config()
        config.desktopControl.showStatusLabel = false
        runner = DesktopAgentRunner(agent: agent, config: { config })
        runner.sleeper = { seconds in
            if seconds >= DesktopAgentRunner.answerTimeout { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        }
        runner.onChange = { [unowned self] view in views.append(view) }
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        XCTAssertNotNil(runner.view.card, "the card shows with the label off")
        runner.approve()
        await task.value
        XCTAssertFalse(views.contains { $0.mode != .idle && $0.label != nil }, "no label in any view while a task runs")

        config.desktopControl.showStatusLabel = true
        views = []
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        let second = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows again") { self.runner.view.mode == .asking }
        runner.approve()
        await second.value
        XCTAssertTrue(views.contains { $0.label != nil }, "the same task with the setting on has a label")
    }

    func testNoOnTheCardDeclinesTheStep() async throws {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        runner.deny()
        await task.value
        XCTAssertTrue(screen.performed.isEmpty, "a no runs nothing")
        XCTAssertEqual(runner.view.mode, .idle)
    }

    func testEscTwiceStopsAWaitingQuestion() async throws {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        runner.receive(.key(code: 53))
        XCTAssertEqual(runner.view.mode, .asking, "one Esc stops nothing")
        runner.receive(.key(code: 53))
        await task.value
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertFalse(agent.isRunning)
        XCTAssertTrue(order.contains { $0.hasPrefix("finished/stopped") || $0.hasPrefix("failed/") || $0 == "idle/off" }, "\(order)")
    }

    func testAStopByEscEndsTheTaskAsStoppedByEscAndTheShortcutDoesNot() async throws {
        for (by, expected) in [("esc", DesktopTask.Stopper.esc), (nil, .shortcut)] as [(String?, DesktopTask.Stopper)] {
            provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
            let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
            try await waitUntil("the question shows") { self.runner.view.mode == .asking }
            if by == "esc" { runner.stop(reason: "Esc", by: .esc) } else { runner.stop() }
            await task.value
            XCTAssertEqual(agent.currentTask?.ending, .stopped(by: expected), "by \(by ?? "nothing")")
            XCTAssertTrue(screen.performed.isEmpty)
        }
    }

    func testTheFlameStaysBesideThePointerOnTheSideFacingTheMiddleAndGoesWithTheRequest() async throws {
        runner.displays = { [DesktopRect(x: 0, y: 0, width: 1440, height: 900), DesktopRect(x: 1440, y: 0, width: 1920, height: 1080)] }
        let started = expectation(description: "the step runs")
        screen.performHook = { _ in started.fulfill(); try? await Task.sleep(nanoseconds: 1_000_000_000) }
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "press cancel"))
        await fulfillment(of: [started], timeout: 5)
        runner.pointerMoved(DesktopPoint(x: 300, y: 300))
        let first = try XCTUnwrap(runner.view.flame)
        XCTAssertEqual(first, DesktopPointerCompanion.anchor(pointer: DesktopPoint(x: 300, y: 300), displays: runner.displays(), current: nil).point)
        XCTAssertNotEqual(first, DesktopPoint(x: 300, y: 300), "the anchor, not the raw pointer")
        XCTAssertGreaterThan(first.x, 300, "left of the middle: the flame is on its right")
        runner.pointerMoved(DesktopPoint(x: 2000, y: 300))
        let second = try XCTUnwrap(runner.view.flame)
        XCTAssertGreaterThan(second.x, 1440, "the flame is on the second display, where the pointer is")
        runner.stop()
        await task.value
        XCTAssertNil(runner.view.flame, "the flame goes home when the task ends")
    }

    func testAScrollAfterTheRequestEndedClearsTheDrawingAndTheRunnerSaysWhenInkShows() async throws {
        var shown: [Bool] = []
        runner.onInkShown = { shown.append($0) }
        let window = DesktopRect(x: 0, y: 0, width: 800, height: 600)
        runner.drawing([DesktopDrawShape(kind: .box, rect: window)], message: nil, window: window, app: "Notes")
        XCTAssertEqual(shown, [true])
        XCTAssertFalse(agent.isRunning, "no request runs")
        runner.receive(.scroll, userData: 0)
        XCTAssertNil(runner.view.ink)
        XCTAssertEqual(shown, [true, false])
        // The runner's own scroll events do not clear it.
        runner.drawing([DesktopDrawShape(kind: .box, rect: window)], message: nil, window: window, app: "Notes")
        runner.receive(.scroll, userData: DesktopInputGuard.ownEventMarker)
        XCTAssertNotNil(runner.view.ink)
        XCTAssertEqual(shown, [true, false, true], "a new drawing replaces nothing, so it is one start")
    }

    func testStopEndsARunningRequest() async throws {
        let started = expectation(description: "the step runs")
        screen.performHook = { _ in started.fulfill(); try? await Task.sleep(nanoseconds: 1_000_000_000) }
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "press cancel"))
        await fulfillment(of: [started], timeout: 5)
        runner.stop()
        await task.value
        XCTAssertFalse(agent.isRunning)
        XCTAssertEqual(runner.view.mode, .idle)
    }

    func testASecondRequestIsRefusedWhileOneRuns() async throws {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        XCTAssertNil(runner.start(transcript: "something else"))
        XCTAssertNil(runner.start(clip: Data("x".utf8), mime: "audio/wav"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        runner.deny()
        await task.value
        XCTAssertNotNil(runner.start(transcript: "scroll down"), "free again once the request ended")
    }

    func testNothingHeardShowsNothing() async throws {
        let task = try XCTUnwrap(runner.start(clip: Data("  ".utf8), mime: "audio/wav"))
        await task.value
        XCTAssertEqual(runner.view.mode, .idle)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testASpeechFailureEndsOnAFailureCard() async throws {
        runner.transcribe = { _, _ in throw DesktopAgentRunnerError.failed("The speech model is not downloaded.") }
        let task = try XCTUnwrap(runner.start(clip: Data("x".utf8), mime: "audio/wav"))
        await task.value
        let failed = try XCTUnwrap(views.first { $0.mode == .failed })
        XCTAssertEqual(failed.card?.kind, "failure")
        XCTAssertEqual(failed.card?.text, "The speech model is not downloaded.")
        XCTAssertEqual(failed.look, .failed)
    }

    func testTheMarkerAndTheTargetArePublished() async throws {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        screen.frames = [1: DesktopRect(x: 10, y: 20, width: 100, height: 30)]
        var highlights: [DesktopAgentView.Target] = []
        runner.onChange = { [unowned self] view in views.append(view); if let target = view.target { highlights.append(target) } }
        agent.showTarget(DesktopHighlight(shape: .outline(DesktopRect(x: 10, y: 20, width: 100, height: 30)), label: "Submit", effect: .click,
                                          landing: DesktopPoint(x: 60, y: 35)))
        let target = try XCTUnwrap(highlights.last)
        XCTAssertEqual(target.shape, "outline")
        XCTAssertEqual(target.label, "Submit")
        XCTAssertEqual(target.effect, "click")
        let json = runner.view.json
        XCTAssertEqual((json["target"] as? [String: Any])?["label"] as? String, "Submit")
        agent.showMarker(DesktopPoint(x: 5, y: 6))
        XCTAssertEqual(runner.view.flame, DesktopPoint(x: 5, y: 6))
    }

    func testTheDrawToolsMarksArePublishedAsTheInkPartAndTheMessageXClearsThem() async throws {
        var parts: [String] = []
        runner.onChange = { [unowned self] view in views.append(view); parts.append(runner.lastPart) }
        let box = DesktopDrawShape(kind: .box, rect: DesktopRect(x: 10, y: 20, width: 100, height: 40), label: "Here")
        runner.drawing([box], message: "Look here", window: DesktopRect(x: 0, y: 0, width: 800, height: 600), app: "Notes")
        XCTAssertEqual(parts, ["ink"])
        let ink = try XCTUnwrap(runner.view.ink)
        XCTAssertEqual(ink.shapes, [box])
        XCTAssertEqual(ink.message, "Look here")
        // The ink part is read alone, with the revision, and the state part leaves it out.
        let wire = runner.view.json(part: "ink")
        XCTAssertEqual(wire["revision"] as? Int, runner.view.revision)
        let shapes = try XCTUnwrap((wire["ink"] as? [String: Any])?["shapes"] as? [[String: Any]])
        XCTAssertEqual(shapes.first?["kind"] as? String, "box")
        XCTAssertEqual((shapes.first?["rect"] as? [String: Any])?["width"] as? Double, 100)
        XCTAssertNil(runner.view.json(part: "state")["ink"])
        XCTAssertNotNil(runner.view.json["ink"])

        // The x on the message with marks left removes the message only.
        runner.clearInk(reason: "the x", messageOnly: true)
        XCTAssertNil(runner.view.ink?.message)
        XCTAssertEqual(runner.view.ink?.shapes.count, 1)
        // The x with no marks, or a clear, ends the ink.
        runner.clearInk(reason: "the x")
        XCTAssertNil(runner.view.ink)
        XCTAssertTrue(runner.view.json(part: "ink")["ink"] is NSNull)
        XCTAssertEqual(parts, ["ink", "ink", "ink"])
        runner.clearInk()
        XCTAssertEqual(parts.count, 3, "clearing nothing publishes nothing")
    }

    func testTheInkClearsWhenTheWindowMovesAndWhenANewRequestStarts() async throws {
        let window = DesktopRect(x: 0, y: 0, width: 800, height: 600)
        runner.drawing([DesktopDrawShape(kind: .arrow, points: [DesktopPoint(x: 1, y: 1), DesktopPoint(x: 50, y: 50)])], message: nil, window: window, app: "Notes")
        screen.frontProbe = DesktopFrontProbe(app: "Notes", frame: window)
        await runner.checkInk()
        XCTAssertNotNil(runner.view.ink, "the window is where it was")
        screen.frontProbe = DesktopFrontProbe(app: "Notes", frame: DesktopRect(x: 200, y: 0, width: 800, height: 600))
        await runner.checkInk()
        XCTAssertNil(runner.view.ink, "the window moved")

        runner.drawing([DesktopDrawShape(kind: .box, rect: window)], message: nil, window: window, app: "Notes")
        provider = FakeProvider([[done()]])
        let task = try XCTUnwrap(runner.start(transcript: "next"))
        XCTAssertNil(runner.view.ink, "a new request clears the drawing")
        await task.value
    }

    func testTheRunningTaskIsTheChipAndTheXStopsIt() async throws {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done("Done.")]])
        var parts: [String] = []
        runner.onChange = { [unowned self] view in views.append(view); parts.append(runner.lastPart) }
        let task = try XCTUnwrap(runner.start(clip: Data("cancel the review".utf8), mime: "audio/wav"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        let chip = try XCTUnwrap(runner.view.chip)
        XCTAssertEqual(chip.title, "cancel the review")
        XCTAssertFalse(chip.showTime)
        XCTAssertTrue(parts.contains("chip"))
        XCTAssertNotNil(runner.view.json(part: "chip")["chip"] as? [String: Any])
        XCTAssertNil(runner.view.json(part: "state")["chip"])
        // The chip's x stops the task.
        runner.stop(reason: "the task chip", by: .taskX)
        await task.value
        XCTAssertNil(runner.view.chip, "the chip goes with the task")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testTheChatsDesktopDoReturnsHowTheRequestEnded() async throws {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Pressed it.")]])
        let result = await runner.runForChat("press cancel")
        XCTAssertEqual(result?.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
    }
}
