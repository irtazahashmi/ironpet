import XCTest
@testable import IronPet
@testable import IronPetCore

/// The weekly review: its automation, the read-only agent, the report and the inbox suggestions. No agent runs and nothing reads the screen.
@MainActor
final class WeeklyReviewTests: AutomationTestCase {
    private var database: Database!
    private var tasks: TaskStore!
    private var store: ReviewStore!
    private var ledger: TimeLedger!
    private var job: ReviewJob!
    private var captureOn = true
    private var calendar = Calendar(identifier: .gregorian)
    /// Friday 4 December 2026, 16:00 UTC. The week started on Monday 30 November.
    private var now = Date()
    private var answer = ""

    override func setUp() async throws {
        try await super.setUp()
        calendar.timeZone = TimeZone(identifier: "UTC")!
        now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 16))!
        database = Database.open(path: nil, migrations: AppMigrations.all).database
        tasks = TaskStore(database: database, now: { [unowned self] in now })
        store = ReviewStore(database: database)
        ledger = TimeLedger(database: database)
        captureOn = true
        job = ReviewJob(store: store, tasks: tasks, ledger: { [unowned self] in ledger }, captureEnabled: { [unowned self] in captureOn },
                        now: { [unowned self] in now }, calendar: { [unowned self] in calendar })
        answer = Self.answer(prMinutes: 370, agentMinutes: 270)
    }

    private func day(_ d: Int, _ hour: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: d, hour: hour))! }

    private func addSpan(_ app: String, _ start: Date, minutes: Double, id: String = UUID().uuidString) {
        ledger.record(ActiveSpan(id: id, start: start, end: start.addingTimeInterval(minutes * 60), app: "com.example." + app.lowercased(), appName: app, title: "", url: nil))
    }

    /// A week with two clear routines: pull requests in the browser, and the agent list.
    private func addWeek() {
        addSpan("Safari", day(1, 10), minutes: 180)
        addSpan("Safari", day(3, 14), minutes: 190)
        addSpan("ironpet", day(2, 9), minutes: 270)
        addSpan("Xcode", day(2, 13), minutes: 300)
        addSpan("Safari", calendar.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 10))!, minutes: 60)   // last week
    }

    private static func answer(prMinutes: Int, agentMinutes: Int) -> String {
        """
        **Your week, 30 November to 4 December**

        12 h 40 m active (last week 1 h 0 m).

        **1. Reviewing pull requests: 6 h 10 m**
        Seen: on Tuesday you spent 48 minutes on PR #412, switching between the diff and the ticket 31 times.
        Try: a review queue dashboard. *Saves about 2 h a week (estimate).*

        **2. Checking on coding agents: 4 h 30 m**
        Seen: on Wednesday 10:12 an agent waited for you for an hour.
        Try: an automation that tells you when an agent needs you.

        ```ironpet-routines
        {"active_minutes": 760, "previous_minutes": 60, "routines": [
          {"key": "review-prs", "title": "Reviewing pull requests", "minutes": \(prMinutes), "evidence": ["Tuesday: 48 minutes on PR #412"], "why": "Four places.", "improvement": "A review queue dashboard."},
          {"key": "check-agents", "title": "Checking on coding agents", "minutes": \(agentMinutes), "evidence": ["Wednesday 10:12: an agent waited an hour"], "why": "Polling.", "improvement": "Tell me when one needs me."}
        ]}
        ```
        """
    }

    struct Posted { var title: String; var text: String; var triggersTurn: Bool }

    /// A rig whose agent answers with `answer`, wired the way the app wires the review.
    private func reviewRig(_ posted: PostedLog) -> Rig {
        let rig = makeRig([ReviewJob.automation(.init(), captureOn: true)])
        rig.service.postNotice = { _, title, text, turn in posted.all.append(Posted(title: title, text: text, triggersTurn: turn)) }
        rig.service.runSession = { [unowned self] _, _, _ in posted.agentRuns += 1; return .success(answer) }
        rig.service.runGate = { [unowned self] automation in automation.id == ReviewAPI.automationID ? job.gate() : .run }
        rig.service.transformAnswer = { [unowned self] automation, text in automation.id == ReviewAPI.automationID ? job.process(text) : text }
        return rig
    }

    final class PostedLog { var all: [Posted] = []; var agentRuns = 0 }

    private func runReview(_ rig: Rig) async {
        _ = await rig.service.call("run_now", ["id": ReviewAPI.automationID], by: "user")
    }

    // MARK: S4

    func testAWeekWithTwoRoutinesPostsOneReportAndKeepsItInTheReviewsList() async {
        addWeek()
        let posted = PostedLog()
        let rig = reviewRig(posted)
        await runReview(rig)
        await until("report") { !posted.all.isEmpty }
        XCTAssertEqual(posted.all.count, 1, "one message")
        let text = posted.all[0].text
        XCTAssertTrue(text.contains("Reviewing pull requests: 6 h 10 m"), text)
        XCTAssertTrue(text.contains("Checking on coding agents: 4 h 30 m"), text)
        XCTAssertTrue(text.contains("Tuesday you spent 48 minutes on PR #412"), "dated evidence")
        XCTAssertFalse(text.contains("ironpet-routines"), "the routines block stays out of the chat")
        XCTAssertTrue(text.contains("2 suggestions are in your inbox with \"Automate this\"."), text)

        let kept = store.reviews()
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0].id, "2026-11-30")
        XCTAssertEqual(kept[0].routines.map(\.key), ["review-prs", "check-agents"])
        XCTAssertEqual(kept[0].routines.map(\.minutes), [370, 270])
        XCTAssertEqual(kept[0].activeMinutes, 940, "the ledger's measured time wins over the agent's number")
        XCTAssertEqual(kept[0].previousMinutes, 60)
        XCTAssertEqual(tasks.suggestions.map(\.title).sorted(), ["Checking on coding agents", "Reviewing pull requests"])
        XCTAssertTrue(tasks.suggestions.allSatisfy { if case .automation(let id, _) = $0.origin { return id == ReviewAPI.automationID } else { return false } })
        XCTAssertTrue(tasks.suggestions.first { $0.title.hasPrefix("Reviewing") }?.notes.contains("Tuesday: 48 minutes on PR #412") ?? false)
    }

    func testTheReviewsListAnswersThroughTheAPIAndOneWeekKeepsOneReport() async {
        addWeek()
        let api = ReviewAPI()
        api.loadReviews = { [unowned self] in store.reviews() }
        _ = job.process(answer)
        _ = job.process(answer)
        XCTAssertEqual(api.reviews().count, 1)
        now = now.addingTimeInterval(7 * 86_400)
        _ = job.process(answer)
        XCTAssertEqual(api.reviews().map(\.id), ["2026-12-07", "2026-11-30"], "newest first")
    }

    func testARoutineWithoutDatedEvidenceOrMinutesIsLeftOut() {
        let text = """
            Report.
            ```ironpet-routines
            {"routines": [{"key": "a", "title": "No evidence", "minutes": 30, "evidence": []},
                          {"key": "b", "title": "No minutes", "minutes": 0, "evidence": ["Monday"]},
                          {"key": "c", "title": "Fine", "minutes": 20, "evidence": ["Monday: 20 minutes"]}]}
            ```
            """
        let report = ReviewReport.parse(text)
        XCTAssertEqual(report.routines.map(\.key), ["c"])
        XCTAssertEqual(report.message, "Report.")
        XCTAssertEqual(ReviewReport.parse("Just text").routines, [])
    }

    // MARK: S5

    func testTheReviewAgentCanOnlyReadAndEveryOtherToolIsDenied() {
        let all = Set(MCPEndpoint.tools.compactMap { $0["name"] as? String })
        let writes = ["automations_create", "automations_update", "automations_delete", "automations_pause", "automations_resume", "automations_run_now",
                      "inbox_add", "inbox_done", "inbox_resolve", "inbox_remove", "inbox_note", "memory_remember", "memory_forget", "memory_merge",
                      "jobs_start", "jobs_followup", "jobs_stop", "agents_create", "agents_update", "agents_delete", "dashboards_create", "dashboards_update",
                      "dashboards_delete", "dashboards_post", "notifications_list"]
        XCTAssertTrue(Set(ReviewJob.readOnlyTools).isSubset(of: all), "every listed tool exists")
        XCTAssertTrue(Set(ReviewJob.readOnlyTools).isDisjoint(with: writes.filter { $0 != "notifications_list" }))
        XCTAssertFalse(ReviewJob.readOnlyTools.contains { $0.hasPrefix("desktop_") || $0.hasPrefix("jobs_") }, "no desktop control and no job that runs")
        XCTAssertTrue(ReviewJob.readOnlyTools.contains("time_report"))
        let denied = Set(ReviewJob.disallowedTools)
        for tool in all.subtracting(ReviewJob.readOnlyTools) {
            XCTAssertTrue(denied.contains(tool) && denied.contains("mcp__ironpet__" + tool), "\(tool) is not denied")
        }
        for tool in ReviewJob.readOnlyTools { XCTAssertFalse(denied.contains(tool), "\(tool) is allowed and denied") }
        for builtIn in ["Bash", "Edit", "Write", "NotebookEdit", "WebFetch"] { XCTAssertTrue(denied.contains(builtIn)) }
        let automation = ReviewJob.automation(.init(), captureOn: true)
        XCTAssertEqual(automation.action.allowedTools, ReviewJob.allowedTools)
        XCTAssertEqual(automation.action.disallowedTools, ReviewJob.disallowedTools)
        XCTAssertTrue(ReviewJob.refusesUnlisted(automation), "an unlisted request is refused, not shown to the user")
        XCTAssertFalse(ReviewJob.refusesUnlisted(Automation(id: "other", name: "x", trigger: .init(type: "interval", minutes: 5), action: .init(type: "bubble", title: "x"))))
    }

    func testTheRouteDeniesAWriteToolEvenWhenItIsNamedAndAllowsATimeReport() {
        func call(_ tool: String, kind: String = "other") -> ACPToolCall { ACPToolCall(id: "c", title: tool, kind: kind, rawInput: [:], toolName: tool) }
        let allowed = ReviewJob.allowedTools, denied = ReviewJob.disallowedTools
        func verdict(_ tool: String, kind: String = "other") -> Bool? {
            if case .answer(let decision) = AutomationSession.route(for: call(tool, kind: kind), allowed: allowed, disallowed: denied) { return decision.allow }
            return nil
        }
        XCTAssertEqual(verdict("mcp__ironpet__time_report"), true)
        XCTAssertEqual(verdict("mcp__ironpet__automations_create"), false)
        XCTAssertEqual(verdict("mcp__ironpet__inbox_add"), false)
        XCTAssertEqual(verdict("Bash", kind: "execute"), false)
        XCTAssertEqual(verdict("Write", kind: "edit"), false)
    }

    // MARK: Retirement and schedule (S9)

    func testTheRetirementOfEarlierBuildsLeavesTheReviewAlone() throws {
        let review = ReviewJob.automation(.init(), captureOn: true)
        XCTAssertNotEqual(review.id, "weekly-review")
        XCTAssertFalse(AutomationDefaults.retiredIDs.contains(review.id))
        XCTAssertNotEqual(review.action.digest, "review")
        let old = Automation(id: "weekly-review", name: "Old", trigger: .init(type: "interval", minutes: 60), action: .init(type: "digest", digest: "review"))
        let data = try JSONEncoder().encode(AutomationFile(automations: [review, old]))
        let stripped = try XCTUnwrap(AutomationDefaults.removingRetired(in: data))
        let ids = ((try JSONSerialization.jsonObject(with: stripped) as? [String: Any])?["automations"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        XCTAssertEqual(ids, [ReviewAPI.automationID])
        XCTAssertNil(AutomationDefaults.removingRetired(in: try JSONEncoder().encode(AutomationFile(automations: [review]))), "nothing to remove")
        XCTAssertEqual(AutomationValidator.validate(review), [])
    }

    func testTheReviewRunsOnFridayAtFourByDefaultAndFollowsSettingsAndCapture() throws {
        let rig = makeRig()
        XCTAssertTrue(ReviewJob.sync(rig.store, config: .init(), captureOn: true))
        var review = try XCTUnwrap(rig.store.automations.first { $0.id == ReviewAPI.automationID })
        XCTAssertEqual(review.trigger.type, "daily")
        XCTAssertEqual(review.trigger.times, ["16:00"])
        XCTAssertEqual(review.trigger.weekdays, ["fri"])
        XCTAssertEqual(review.action.effectiveSession, "own")
        XCTAssertEqual(review.action.effectiveReport, "chat")
        XCTAssertTrue(review.enabled)
        XCTAssertFalse(ReviewJob.sync(rig.store, config: .init(), captureOn: true), "nothing changed")

        ReviewJob.sync(rig.store, config: .init(weekday: 2, hour: 9, minute: 30), captureOn: true)
        review = try XCTUnwrap(rig.store.automations.first { $0.id == ReviewAPI.automationID })
        XCTAssertEqual([review.trigger.times, review.trigger.weekdays].compactMap { $0 }.flatMap { $0 }, ["09:30", "mon"])

        ReviewJob.sync(rig.store, config: .init(enabled: false), captureOn: true)
        XCTAssertFalse(try XCTUnwrap(rig.store.automations.first { $0.id == ReviewAPI.automationID }).enabled, "turned off in Settings")
        ReviewJob.sync(rig.store, config: .init(), captureOn: false)
        XCTAssertFalse(try XCTUnwrap(rig.store.automations.first { $0.id == ReviewAPI.automationID }).enabled, "off while capture is off")
        ReviewJob.sync(rig.store, config: .init(), captureOn: true)
        XCTAssertTrue(try XCTUnwrap(rig.store.automations.first { $0.id == ReviewAPI.automationID }).enabled)
        XCTAssertEqual(rig.store.automations.filter { $0.id == ReviewAPI.automationID }.count, 1)
    }

    func testTheUsersEditToThePromptOrAgentSurvivesASync() throws {
        let rig = makeRig()
        ReviewJob.sync(rig.store, config: .init(), captureOn: true)
        try rig.store.update(ReviewAPI.automationID) { $0.action.model = "fast"; $0.action.agent = nil }
        ReviewJob.sync(rig.store, config: .init(hour: 8), captureOn: true)
        XCTAssertEqual(rig.store.automations.first { $0.id == ReviewAPI.automationID }?.action.model, "fast")
    }

    func testThePromptIsAnEditablePromptWithADefault() {
        XCTAssertFalse(Prompts.text(ReviewJob.promptID).isEmpty)
        XCTAssertNotNil(Prompts.info(ReviewJob.promptID))
        XCTAssertTrue(ReviewJob.automation(.init(), captureOn: true).action.prompt?.contains("{{prompt.time-review}}") ?? false)
    }

    // MARK: S8

    func testWithCaptureOffTheAgentNeverRunsAndTheChatGetsOneNoteOnce() async {
        captureOn = false
        let posted = PostedLog()
        let rig = reviewRig(posted)
        await runReview(rig)
        await until("note") { !posted.all.isEmpty }
        XCTAssertEqual(posted.agentRuns, 0, "no agent on empty data")
        XCTAssertEqual(posted.all.map(\.text), [ReviewJob.needsCapture])
        XCTAssertFalse(posted.all[0].triggersTurn)
        await runReview(rig)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(posted.all.count, 1, "the note comes once")
        XCTAssertEqual(posted.agentRuns, 0)
        XCTAssertEqual(job.unavailableReason, ReviewJob.needsCapture, "Settings reads the same reason")
        XCTAssertTrue(store.reviews().isEmpty)
    }

    func testWithCaptureOnButNoTimeCountedNothingIsPostedAndNoAgentRuns() async {
        let posted = PostedLog()
        let rig = reviewRig(posted)
        await runReview(rig)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(posted.agentRuns, 0)
        XCTAssertEqual(posted.all.count, 0)
        XCTAssertNotNil(job.unavailableReason)
        addWeek()
        XCTAssertNil(job.unavailableReason)
    }

    func testTimeFromAnotherComputerCountsForTheReview() {
        XCTAssertNotNil(job.unavailableReason)
        ledger.record(ActiveSpan(id: "dev1:s1", start: day(1, 10), end: day(1, 12), app: "com.example.editor", appName: "Editor", title: "", device: "Work laptop"))
        XCTAssertNil(job.unavailableReason, "a server that only receives time from a desktop app can run the review")
        XCTAssertEqual(ledger.spans(since: day(1, 0), until: day(2, 0)).first?.device, "Work laptop")
    }

    // MARK: S7

    func testADismissedRoutineIsNotSuggestedAgainUnlessTheTimeOnItGrew() throws {
        addWeek()
        _ = job.process(answer)
        let first = try XCTUnwrap(tasks.suggestions.first { $0.title == "Reviewing pull requests" })
        try tasks.remove(first.id)
        XCTAssertEqual(tasks.suggestions.count, 1)

        // Next week, the same routine with no more time on it.
        now = now.addingTimeInterval(7 * 86_400)
        _ = job.process(Self.answer(prMinutes: 370, agentMinutes: 270))
        XCTAssertFalse(tasks.suggestions.contains { $0.title == "Reviewing pull requests" }, "dismissed and no more time on it")
        XCTAssertEqual(tasks.suggestions.filter { $0.title == "Checking on coding agents" }.count, 1, "the open one is updated, not repeated")

        // The week after, it grew.
        now = now.addingTimeInterval(7 * 86_400)
        _ = job.process(Self.answer(prMinutes: 480, agentMinutes: 270))
        let again = tasks.suggestions.filter { $0.title == "Reviewing pull requests" }
        XCTAssertEqual(again.count, 1, "back, because the time grew")
        XCTAssertTrue(again.first?.notes.contains("8 h 0 m") ?? false)
    }

    func testADoneRoutineIsTreatedLikeADismissedOne() throws {
        _ = job.process(answer)
        try tasks.done(try XCTUnwrap(tasks.suggestions.first { $0.title == "Checking on coding agents" }).id)
        now = now.addingTimeInterval(7 * 86_400)
        _ = job.process(answer)
        XCTAssertFalse(tasks.suggestions.contains { $0.title == "Checking on coding agents" })
    }

    // MARK: S6

    func testAutomateThisHandsTheSuggestionAndItsEvidenceToTheAgentAndCreatesNothing() throws {
        _ = job.process(answer)
        let item = try XCTUnwrap(tasks.suggestions.first { $0.title == "Reviewing pull requests" })
        let prompt = AutomateHandoff.prompt(for: item)
        XCTAssertTrue(prompt.contains("Reviewing pull requests"))
        XCTAssertTrue(prompt.contains("Tuesday: 48 minutes on PR #412"), "the evidence")
        XCTAssertTrue(prompt.contains("A review queue dashboard"), "the proposal")
        XCTAssertTrue(prompt.contains("Do not create, change, file or send anything until the user agrees"))

        let api = ReviewAPI()
        var sent: [(String, String)] = []
        api.suggestions = { [unowned self] in tasks.suggestions }
        api.startChat = { sent.append(($0, $1)) }
        let automationsBefore = makeRig().store.automations
        XCTAssertTrue(api.automate(item.id))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].0, prompt)
        XCTAssertEqual(sent[0].1, "Reviewing pull requests")
        XCTAssertEqual(tasks.suggestions.count, 2, "pressing the button creates and removes nothing")
        XCTAssertEqual(makeRig().store.automations, automationsBefore)
        XCTAssertFalse(api.automate("not-an-item"))
        let other = tasks.suggest([TaskSuggestion.Draft(key: "x", title: "Mail")], automation: "mail", name: "Mail")
        XCTAssertFalse(api.automate(other[0].id), "only the review's own items")
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(api.isReviewSuggestion(item))
    }

    func testTheRetentionPrunesOldReviews() {
        _ = job.process(answer)
        XCTAssertEqual(store.prune(olderThanDays: 30, now: now), 0)
        XCTAssertEqual(store.prune(olderThanDays: 30, now: now.addingTimeInterval(60 * 86_400)), 1)
        XCTAssertTrue(store.reviews().isEmpty)
    }
}
