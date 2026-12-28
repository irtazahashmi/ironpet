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

    func testTheChatsDesktopDoReturnsHowTheRequestEnded() async throws {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Pressed it.")]])
        let result = await runner.runForChat("press cancel")
        XCTAssertEqual(result?.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
    }
}
