import XCTest
@testable import IronPetCore

/// The standing task (S155 to S165): one task changed by `update_task`, no step or time limit, one end path, a cost notice that informs.
@MainActor
final class DesktopTaskTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var provider: FakeProvider?
    private var tasks: [DesktopTask?] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.onTask = { [unowned self] in tasks.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    // MARK: S155

    func testAddKeepsTheStepListAndReplaceClearsIt() async {
        var task = DesktopTask(text: "play chess until the game ends", startedAt: t0)
        XCTAssertTrue(task.isRunning)
        _ = task.steps.apply(["items": ["open board", "move"]])
        task.apply(.add("and tell me the score after each move"), at: t0.addingTimeInterval(5))
        XCTAssertEqual(task.text, "play chess until the game ends; and tell me the score after each move")
        XCTAssertEqual(task.revisions, [.init(change: .add("and tell me the score after each move"), at: t0.addingTimeInterval(5))])
        XCTAssertEqual(task.steps.items.count, 2, "an add keeps the step list")
        task.apply(.replace("open my calendar instead"), at: t0.addingTimeInterval(9))
        XCTAssertEqual(task.text, "open my calendar instead")
        XCTAssertTrue(task.steps.isEmpty, "a replace clears it")
        XCTAssertEqual(task.revisions.last?.change, .replace("open my calendar instead"))
        XCTAssertEqual(task.revisionLines, ["Task changed: added and tell me the score after each move", "Task replaced: open my calendar instead"])
    }

    func testATaskEndsOnceAndIgnoresChangesAfterwards() async {
        var task = DesktopTask(text: "watch the build", startedAt: t0)
        task.end(.stopped(by: .taskX))
        task.end(.done("Finished."))
        XCTAssertEqual(task.ending, .stopped(by: .taskX))
        task.apply(.add("and more"))
        XCTAssertEqual(task.text, "watch the build")
        XCTAssertFalse(task.isRunning)
        XCTAssertEqual(DesktopTask.Ending.stopped(by: .modeOff(.call(apps: ["Zoom"]))), .stopped(by: .modeOff(.call(apps: ["Zoom"]))))
    }

    // MARK: S156

    func testTheModelDecidesAddOrReplaceThroughUpdateTask() async {
        provider = FakeProvider([[call("update_task", ["mode": "add", "task": "also tell me the score"])],
                                 [call("update_task", ["mode": "replace", "task": "open my calendar instead"])],
                                 [call("done", ["summary": "Done."])]])
        let result = await run("play chess")
        XCTAssertEqual(result.kind, .done)
        let kinds = tasks.compactMap { $0?.text }
        XCTAssertEqual(kinds.first, "play chess")
        XCTAssertTrue(kinds.contains("play chess; also tell me the score"), "\(kinds)")
        XCTAssertTrue(kinds.contains("open my calendar instead"), "\(kinds)")
        XCTAssertEqual(agent.currentTask?.ending, .done("Done."))
        XCTAssertEqual(agent.currentTask?.revisions.count, 2)
    }

    func testAMidTaskSentenceWithoutUpdateTaskLeavesTheTaskAsItWas() async {
        provider = FakeProvider([[call("scroll", ["direction": "down"])], [call("done", ["summary": "Done."])]])
        _ = await run("scroll for me")
        XCTAssertEqual(agent.currentTask?.text, "scroll for me")
        XCTAssertTrue(agent.currentTask?.revisions.isEmpty == true)
    }

    func testUpdateTaskWithAnotherModeIsAnError() async {
        provider = FakeProvider([[call("update_task", ["mode": "merge", "task": "x"])], [call("done", ["summary": "Done."])]])
        _ = await run("scroll for me")
        guard case .results(let results, _)? = provider?.histories.last?.last(where: { if case .results = $0 { return true } else { return false } }) else { return XCTFail("no results") }
        XCTAssertTrue(results[0].outcome.isError)
        XCTAssertEqual(agent.currentTask?.text, "scroll for me")
    }

    // MARK: S159, S161

    func testAWaitHasNoUpperBound() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        for seconds in [900.0, 7_200, 86_400] {
            XCTAssertEqual(try DesktopWait.parse(args: ["max_seconds": seconds], now: now, timeZone: .current).get().maxSeconds, seconds)
        }
        XCTAssertEqual(try DesktopWait.parse(args: [:], now: now, timeZone: .current).get().maxSeconds, 60)
    }

    func testThePromptHasTheStandingTaskParagraphAndNoLimit() async {
        let prompt = DesktopAgentPrompt.system
        XCTAssertTrue(prompt.contains("There is one standing task: the user's request, changed only by update_task. Keep working on it until it is finished or the user stops it. There is no limit on steps or time. Only you end it, with done."))
        XCTAssertTrue(prompt.contains("call update_task with mode add or replace"))
        XCTAssertFalse(prompt.contains("or you run out of steps"))
        XCTAssertFalse(prompt.contains("Otherwise you get the new tree after your calls"))
    }

    // MARK: S162

    func testEveryWayOfEndingEndsTheTaskOnce() async {
        let cases: [(String, (DesktopAgent) -> Void, DesktopTask.Ending)] = [
            ("shortcut", { $0.stop(reason: "shortcut", by: .shortcut) }, .stopped(by: .shortcut)),
            ("esc", { $0.stop(reason: "Esc", by: .esc) }, .stopped(by: .esc)),
            ("x", { $0.stop(reason: "x", by: .helperX) }, .stopped(by: .helperX)),
            ("task x", { $0.stop(reason: "x", by: .taskX) }, .stopped(by: .taskX)),
            ("main agent", { $0.stop(reason: "main", by: .mainAgent) }, .stopped(by: .mainAgent)),
            ("mode off", { $0.stop(reason: "off", by: .modeOff(.settings)) }, .stopped(by: .modeOff(.settings))),
            ("voice", { $0.stop(reason: "you said stop") }, .stopped(by: .voice)),
        ]
        for (name, stop, ending) in cases {
            tasks = []
            screen = FakeScreen()
            agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in true }))
            agent.makeProvider = { [unowned self] in provider }
            agent.onTask = { [unowned self] in tasks.append($0) }
            provider = FakeProvider([[call("scroll", ["direction": "down"])], [call("scroll", ["direction": "down", "amount": 2.0])], [call("done", ["summary": "x"])]])
            screen.during = { [unowned self] _ in stop(agent) }
            let result = await run("keep going")
            XCTAssertEqual(result.kind, .stopped, name)
            XCTAssertEqual(agent.currentTask?.ending, ending, name)
            XCTAssertEqual(tasks.filter { $0 == nil }.count, 1, "\(name): one end")
        }
    }

    func testAFailureEndsTheTaskAsFailed() async {
        provider = FakeProvider([[call("done", ["summary": "I could not find it.", "outcome": "not_found"])]])
        let result = await run("find the thing")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(agent.currentTask?.ending, .failed("I could not find it."))
    }

    // MARK: S163

    func testTheCostNoticeComesOncePerDollarWithAPrice() async {
        var task = DesktopTask(text: "watch", startedAt: t0)
        task.add(cost: 0.6, tokens: nil)
        XCTAssertNil(task.nextCostNotice())
        task.add(cost: 0.5, tokens: nil)
        XCTAssertEqual(task.nextCostNotice(), "This task has cost about $1.00 so far. Say stop to end it.")
        XCTAssertNil(task.nextCostNotice(), "once per dollar")
        task.add(cost: 1.2, tokens: nil)
        XCTAssertEqual(task.nextCostNotice(), "This task has cost about $2.00 so far. Say stop to end it.")
    }

    func testWithoutAPriceTheNoticeCountsTokens() async {
        var task = DesktopTask(text: "watch", startedAt: t0)
        task.add(cost: nil, tokens: 1_400_000)
        XCTAssertNil(task.nextCostNotice())
        task.add(cost: nil, tokens: 200_000)
        XCTAssertEqual(task.nextCostNotice(), "This task has used about 1.6 million tokens so far. Say stop to end it.")
    }

    func testTheCostNoticeIsSpokenAsAPlainNoticeThatEndsNothing() async {
        let notice = DesktopEndNotice(text: "This task has cost about $1.00 so far. Say stop to end it.", spoken: "This task has cost about $1.00 so far. Say stop to end it.", kind: .notice, closable: true)
        let context = DesktopEndNotice.SpeakContext(speechOn: true, quiet: false, voiceModeActive: false, chatReading: false, startedByChat: false, speakReplies: true)
        XCTAssertTrue(DesktopEndNotice.speaks(notice, context: context))
    }

    // MARK: S164

    func testHoursOfWaitsAndUpdatesNeverTriggerTheNoProgressStop() async {
        var progress = DesktopProgress(tree: "same")
        for index in 0..<400 {
            let name = index % 3 == 0 ? "wait" : (index % 3 == 1 ? "update_task" : "wait")
            XCTAssertEqual(progress.record(calls: [call(name)], tree: "same", pictureChanged: false, held: false), .fine, "turn \(index)")
        }
    }

    // MARK: S165

    func testTheHelperLogSaysHowLongATaskRunsAndListsItsRevisions() async {
        let activity = DesktopActivity()
        activity.start(request: "watch the build", source: .voice, at: t0)
        activity.action("Task changed: added tell me when it fails")
        let now = t0.addingTimeInterval(14 * 60 + 10)
        let rows = DesktopHelperLog.rows(from: activity.entries(limit: 10, at: now), now: now)
        XCTAssertEqual(rows.first?.ending, "Running for 14 min")
        XCTAssertEqual(rows.first?.actions, ["Task changed: added tell me when it fails"])
        activity.finish(kind: .done, summary: "Done.", at: now)
        let after = DesktopHelperLog.rows(from: activity.entries(limit: 10, at: now), now: now)
        XCTAssertEqual(after.first?.ending, "Done")
    }
}
