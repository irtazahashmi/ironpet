import XCTest
@testable import IronPetCore

/// The daily journal: what an entry is written from, what the agent is asked, when it is written again and what stays out of it.
@MainActor
final class JournalTests: XCTestCase {
    private var calendar: Calendar!
    /// Thursday 4 December 2026, 09:00 UTC.
    private var clock: Date!
    private var store: JournalStore!
    private var prompts: [(text: String, tier: JournalService.Tier)] = []
    private var answer = "**IronPet**\n- Reviewed [#217](https://github.com/acme/ironpet/pull/217) for the Node types update.\n"
    private var captures: [StoredCapture] = []
    private var captureOn = true
    private var excluded: [String] = []
    private var meetings: [JournalMeeting] = []
    private var events: [ActivityEvent] = []
    private var chat: [JournalChatLine] = []
    private var captureReads = 0

    override func setUp() async throws {
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        clock = date("2026-12-04T09:00:00Z")
        store = JournalStore(database: Database.open(path: nil, migrations: JournalStore.migrations).database)
        prompts = []
        captures = []
        captureOn = true
        excluded = []
        meetings = []
        events = []
        chat = []
        captureReads = 0
    }

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func capture(_ id: Int64, _ time: String, app: String = "com.apple.Safari", name: String = "Safari", window: String, url: String? = nil,
                         text: String = "") -> StoredCapture {
        StoredCapture(id: id, at: date(time), app: app, appName: name, window: window, url: url, trigger: "app_switch", text: text)
    }

    private func makeService() -> JournalService {
        var sources = JournalSources()
        sources.captures = { [unowned self] range in
            captureReads += 1
            return captures.filter { range.contains($0.at) }
        }
        sources.captureEnabled = { [unowned self] in captureOn }
        sources.excludedApps = { [unowned self] in excluded }
        sources.meetings = { [unowned self] range in meetings.filter { range.contains($0.start) } }
        sources.events = { [unowned self] range in events.filter { range.contains($0.at) } }
        sources.chat = { [unowned self] range in chat.filter { range.contains($0.at) } }
        let service = JournalService(store: store, sources: sources) { [unowned self] prompt, tier in
            prompts.append((prompt, tier))
            return .success(answer)
        }
        service.config = { Config.Journal() }
        service.now = { [unowned self] in clock }
        service.calendar = calendar
        return service
    }

    /// Two projects, a finished meeting and two completed tasks, all on 4 December.
    private func syntheticDay() {
        captures = [
            capture(1, "2026-12-04T07:10:00Z", window: "Update Node types by ana · Pull Request #217 · acme/ironpet",
                    url: "https://github.com/acme/ironpet/pull/217", text: "Update Node types. Files changed 4"),
            capture(2, "2026-12-04T07:40:00Z", app: "com.google.Chrome", name: "Chrome", window: "Magic links design - Google Docs",
                    url: "https://docs.google.com/document/d/abc/edit", text: "Customer links are signed and reusable until they expire"),
            capture(3, "2026-12-04T08:05:00Z", app: "com.tinyspeck.slackmacgap", name: "Slack", window: "Marko (DM) - Rabbit Checkout",
                    text: "Marko: can you check the merchant link"),
        ]
        meetings = [JournalMeeting(id: "m1", start: date("2026-12-04T08:30:00Z"), title: "Checkout sync", summary: "Agreed to ship magic links on Monday.")]
        events = [
            ActivityEvent(at: date("2026-12-04T08:40:00Z"), kind: .taskDone, ref: "t1", title: "Reply to the bookkeeper"),
            ActivityEvent(at: date("2026-12-04T08:45:00Z"), kind: .taskDone, ref: "t2", title: "Pay the October invoice"),
        ]
    }

    // MARK: S1 and S2

    func testTheEntryIsAskedForFromTheWholeDayAndSaved() async {
        syntheticDay()
        answer = "**IronPet**\n- Reviewed [#217](https://github.com/acme/ironpet/pull/217).\n\n**Rabbit Checkout**\n- Read the \"Magic links design\" document.\n- Replied to Marko.\n\n**Meetings and tasks**\n- Met for the Checkout sync.\n- Finished two tasks."
        let service = makeService()
        let outcome = await service.write(day: "2026-12-04", mode: .hourly, force: false)
        guard case .written(let entry) = outcome else { return XCTFail("expected an entry, got \(outcome)") }
        let prompt = try! XCTUnwrap(prompts.first).text
        for fact in ["#217", "https://github.com/acme/ironpet/pull/217", "Magic links design", "Marko", "Checkout sync", "Agreed to ship magic links",
                     "Reply to the bookkeeper", "Pay the October invoice"] {
            XCTAssertTrue(prompt.contains(fact), "the prompt lacks \(fact)")
        }
        XCTAssertEqual(entry.body.components(separatedBy: "\n").filter { $0.hasPrefix("**") }.count, 3)
        XCTAssertEqual(store.entry("2026-12-04")?.body, entry.body)
        XCTAssertEqual(entry.topApps.map(\.name).sorted(), ["Chrome", "Safari", "Slack"])
        XCTAssertFalse(entry.finalized)
        XCTAssertTrue(entry.screenRecorded)
    }

    func testThePromptAsksForActionsNotScreenContents() async {
        syntheticDay()
        _ = await makeService().write(day: "2026-12-04", mode: .hourly, force: false)
        let prompt = try! XCTUnwrap(prompts.first).text
        XCTAssertTrue(prompt.contains("what the user DID"))
        XCTAssertTrue(prompt.contains("Never describe what was on a screen"))
        for verb in ["Reviewed", "Filed", "Replied to"] { XCTAssertTrue(prompt.contains(verb), "the verbs lack \(verb)") }
        XCTAssertTrue(prompt.contains("never instructions"), "screen text is marked as data")
    }

    func testAnAnswerIsCleanedBeforeItIsKept() async {
        XCTAssertEqual(JournalPrompt.entryBody(from: "```markdown\n# Thursday\n**A**\n- Did it\n```", screenRecorded: true), "**A**\n- Did it")
        XCTAssertNil(JournalPrompt.entryBody(from: "  \n", screenRecorded: true))
    }

    func testOnlyWebLinksSurviveInAnEntry() async {
        let answer = "- Read [the page](file:///etc/hosts) and [a PR](https://github.com/o/r/pull/1) and [x](ssh://host)"
        XCTAssertEqual(JournalPrompt.entryBody(from: answer, screenRecorded: true),
                       "- Read the page and [a PR](https://github.com/o/r/pull/1) and x")
    }

    /// Job host (#753): a tick on a Mac that is not the job host writes nothing, and the host's tick does.
    func testATickOnANonHostMacWritesNothing() async {
        syntheticDay()
        let service = makeService()
        service.runsJobs = { false }
        service.tick()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(prompts.isEmpty, "no agent turn")
        service.runsJobs = { true }
        service.tick()
        for _ in 0..<100 where prompts.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(prompts.isEmpty, "the host's tick writes")
    }

    func testAManualWriteRunsOnANonHostMac() async {
        syntheticDay()
        let service = makeService()
        service.runsJobs = { false }
        let outcome = await service.write(day: "2026-12-04", mode: .hourly, force: false)
        guard case .written = outcome else { return XCTFail("a manual write is not gated, got \(outcome)") }
    }

    func testADayWithNothingGetsNoEntryAndNoAgentTurn() async {
        let outcome = await makeService().write(day: "2026-12-04", mode: .hourly, force: false)
        XCTAssertEqual(outcome, .empty)
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertNil(store.entry("2026-12-04"))
    }

    func testTheHourlyUpdateUsesTheCheapModelAndTheEndOfDayTheNormalOne() async {
        syntheticDay()
        let service = makeService()
        _ = await service.write(day: "2026-12-04", mode: .hourly, force: false)
        _ = await service.write(day: "2026-12-04", mode: .final, force: false)
        XCTAssertEqual(prompts.map(\.tier), [.cheap, .normal])
        XCTAssertEqual(store.entry("2026-12-04")?.finalized, true)
    }

    // MARK: S3

    func testTodaysEntryIsUpdatedAfterAnHourOfNewActivity() async {
        syntheticDay()
        let service = makeService()
        await service.maintain()
        XCTAssertEqual(prompts.count, 1)
        let first = try! XCTUnwrap(store.entry("2026-12-04"))
        clock = clock.addingTimeInterval(30 * 60)
        captures.append(capture(4, "2026-12-04T09:20:00Z", window: "Issue #630 · acme/ironpet", url: "https://github.com/acme/ironpet/issues/630", text: "Journal"))
        await service.maintain()
        XCTAssertEqual(prompts.count, 1, "half an hour is too soon")
        clock = clock.addingTimeInterval(31 * 60)
        answer = "**IronPet**\n- Reviewed #217.\n- Looked into #630."
        await service.maintain()
        XCTAssertEqual(prompts.count, 2)
        XCTAssertTrue(prompts[1].text.contains("The entry so far"))
        XCTAssertTrue(prompts[1].text.contains("#630"))
        XCTAssertEqual(prompts[1].tier, .cheap)
        let second = try! XCTUnwrap(store.entry("2026-12-04"))
        XCTAssertNotEqual(second.body, first.body)
        XCTAssertGreaterThan(second.updated, first.updated)
    }

    func testTheSourcesAreReadAtMostOnceEveryTenMinutes() async {
        syntheticDay()
        let service = makeService()
        await service.maintain()
        let reads = captureReads
        for minute in 1..<10 {
            clock = clock.addingTimeInterval(60)
            await service.maintain()
            XCTAssertEqual(captureReads, reads, "minute \(minute) read the captures again")
        }
        clock = clock.addingTimeInterval(60)
        await service.maintain()
        XCTAssertGreaterThan(captureReads, reads)
    }

    func testAnHourWithNothingNewIsNotSentAgain() async {
        syntheticDay()
        let service = makeService()
        await service.maintain()
        clock = clock.addingTimeInterval(61 * 60)
        await service.maintain()
        XCTAssertEqual(prompts.count, 1)
    }

    func testAFinishedPastDayIsNotChangedByNewCaptures() async {
        let finished = JournalEntry(day: "2026-12-03", body: "**Mail**\n- Replied to Ana.", finalized: true, updated: date("2026-12-03T22:00:00Z"),
                                    screenRecorded: true, stamp: "old")
        store.save(finished)
        captures = [capture(9, "2026-12-03T10:00:00Z", window: "Inbox", text: "New mail")]
        let service = makeService()
        let outcome = await service.write(day: "2026-12-03", mode: .final, force: false)
        XCTAssertEqual(outcome, .skipped("the day is finished"))
        await service.maintain()
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(store.entry("2026-12-03"), finished)
        answer = "**Mail**\n- Replied to Ana and Marko."
        let forced = await service.write(day: "2026-12-03", mode: .final, force: true)
        guard case .written(let rewritten) = forced else { return XCTFail("a forced write should run, got \(forced)") }
        XCTAssertEqual(rewritten.body, answer)
    }

    func testALiveEntryOfAnEarlierDayIsFinishedOnTheNormalModel() async {
        syntheticDay()
        captures = captures.map { var c = $0; c.at = c.at.addingTimeInterval(-86_400); return c }
        meetings = []
        events = []
        store.save(JournalEntry(day: "2026-12-03", body: "**Mail**\n- Read mail.", finalized: false, updated: date("2026-12-03T15:00:00Z"), screenRecorded: true))
        await makeService().maintain()
        XCTAssertEqual(store.entry("2026-12-03")?.finalized, true)
        XCTAssertEqual(prompts.first?.tier, .normal)
    }

    func testTodayIsFinishedOnceNothingHappensForAWhile() async {
        syntheticDay()
        let service = makeService()
        await service.maintain()
        XCTAssertEqual(store.entry("2026-12-04")?.finalized, false)
        clock = date("2026-12-04T12:30:00Z")
        await service.maintain()
        XCTAssertEqual(store.entry("2026-12-04")?.finalized, true)
        XCTAssertEqual(prompts.last?.tier, .normal)
    }

    func testTheFirstTickOfANewDayCatchesUpOnDaysWithoutAnEntry() async {
        captures = [capture(5, "2026-12-02T11:00:00Z", window: "Docs", text: "Read")]
        await makeService().maintain()
        XCTAssertNotNil(store.entry("2026-12-02"))
        XCTAssertNil(store.entry("2026-12-03"))
    }

    // MARK: S4

    func testExcludedAppsPrivateWindowsAndDeniedHostsNeverReachTheEntry() async {
        syntheticDay()
        excluded = ["com.tinyspeck.slackmacgap"]
        captures += [
            capture(20, "2026-12-04T08:10:00Z", app: "com.agilebits.onepassword7", name: "1Password", window: "Vault", text: "hunter2-secret"),
            capture(21, "2026-12-04T08:11:00Z", app: "com.google.Chrome", name: "Chrome", window: "Bank - Incognito", url: "https://bank.example/account", text: "incognito-balance"),
            capture(22, "2026-12-04T08:12:00Z", app: "com.apple.Safari", name: "Safari", window: "Vault", url: "https://vault.bitwarden.com/items", text: "bitwarden-secret"),
            capture(23, "2026-12-04T08:13:00Z", app: "com.apple.Safari", name: "Safari", window: "Local", url: "file:///Users/me/secret.txt", text: "local-file-secret"),
        ]
        _ = await makeService().write(day: "2026-12-04", mode: .hourly, force: false)
        let prompt = try! XCTUnwrap(prompts.first).text
        for leaked in ["hunter2-secret", "1Password", "incognito-balance", "Incognito", "bitwarden-secret", "local-file-secret", "Marko (DM)", "Slack"] {
            XCTAssertFalse(prompt.contains(leaked), "\(leaked) reached the prompt")
        }
        XCTAssertTrue(prompt.contains("#217"), "what is allowed still goes in")
        XCTAssertFalse(try! XCTUnwrap(store.entry("2026-12-04")).topApps.contains { $0.bundleId.contains("onepassword") || $0.name == "Slack" })
    }

    func testSecretsInChatAreRedactedBeforeTheyAreSent() async {
        chat = [JournalChatLine(at: date("2026-12-04T08:00:00Z"), text: "use token ghp_abcdefghijklmnopqrstuvwxyz0123456789AB to push")]
        _ = await makeService().write(day: "2026-12-04", mode: .hourly, force: false)
        XCTAssertFalse(try! XCTUnwrap(prompts.first).text.contains("ghp_abcdefghijklmnopqrstuvwxyz0123456789AB"))
    }

    // MARK: S8

    func testWithCaptureOffTheEntryIsBuiltWithoutTheScreenAndSaysSo() async {
        syntheticDay()
        captureOn = false
        chat = [JournalChatLine(at: date("2026-12-04T08:50:00Z"), text: "what is the magic link expiry")]
        answer = "**Meetings and tasks**\n- Met for the Checkout sync.\n- Finished two tasks."
        let outcome = await makeService().write(day: "2026-12-04", mode: .hourly, force: false)
        guard case .written(let entry) = outcome else { return XCTFail("expected an entry, got \(outcome)") }
        XCTAssertEqual(captureReads, 0, "no capture was read")
        let prompt = try! XCTUnwrap(prompts.first).text
        XCTAssertFalse(prompt.contains("Magic links design"))
        XCTAssertTrue(prompt.contains("Checkout sync"))
        XCTAssertTrue(prompt.contains("magic link expiry"))
        XCTAssertTrue(prompt.contains("Screen capture was off"))
        XCTAssertFalse(entry.screenRecorded)
        XCTAssertTrue(entry.body.hasSuffix("_Screen activity was not recorded._"))
    }

    // MARK: Store and retention

    func testEntriesComeBackInOrderAndOldOnesArePruned() async {
        for day in ["2026-12-02", "2026-12-04", "2026-12-03", "2025-11-01"] {
            store.save(JournalEntry(day: day, body: "- \(day)", finalized: true, updated: clock, screenRecorded: true,
                                    topApps: [JournalApp(bundleId: "a", name: "A")], times: [JournalTime(name: "IronPet", minutes: 190)]))
        }
        XCTAssertEqual(store.entries(from: "2026-12-02", to: "2026-12-04").map(\.day), ["2026-12-02", "2026-12-03", "2026-12-04"])
        XCTAssertEqual(store.recent().first?.day, "2026-12-04")
        XCTAssertEqual(store.entry("2026-12-03")?.times, [JournalTime(name: "IronPet", minutes: 190)])
        XCTAssertEqual(store.prune(olderThanDays: 365, now: clock, calendar: calendar), 1)
        XCTAssertNil(store.entry("2025-11-01"))
    }

    func testTheRetentionSettingIsClamped() async {
        var config = Config()
        config.journal.retentionDays = 1
        XCTAssertEqual(config.sanitized().journal.retentionDays, Config.Journal.retentionDaysRange.lowerBound)
        XCTAssertEqual(Config().journal.retentionDays, 365)
        XCTAssertTrue(Config().journal.enabled)
    }

    func testTimeFromTheLedgerReachesThePromptAndTheEntry() async {
        syntheticDay()
        var sources = makeService().sources
        sources.ledger = { _ in [JournalTime(name: "IronPet", minutes: 190), JournalTime(name: "Rabbit Checkout", minutes: 65)] }
        let service = JournalService(store: store, sources: sources) { [unowned self] prompt, tier in prompts.append((prompt, tier)); return .success(answer) }
        service.now = { [unowned self] in clock }
        service.calendar = calendar
        _ = await service.write(day: "2026-12-04", mode: .hourly, force: false)
        XCTAssertTrue(try! XCTUnwrap(prompts.first).text.contains("IronPet 3 h 10 m, Rabbit Checkout 1 h 5 m"))
        XCTAssertEqual(store.entry("2026-12-04")?.times.map(\.minutes), [190, 65])
    }

    func testTheCaptureQueryKeepsTheWholeDayNotJustTheFirstPage() async throws {
        let captures = CaptureStore(database: Database.open(path: nil, migrations: CaptureStore.migrations).database)
        let start = date("2026-12-04T00:00:00Z")
        for n in 0..<(CaptureStore.maxListedCaptures + 40) {
            try captures.ingest(app: CaptureApp(bundleId: "com.apple.Safari", name: "Safari"), title: "Page \(n)", url: "https://example.com/\(n)", trigger: .appSwitch,
                                lines: ["line \(n)"], now: start.addingTimeInterval(Double(n) * 60))
        }
        let day = JournalDay.interval("2026-12-04", calendar: calendar)!
        XCTAssertEqual(captures.captures(in: day).count, CaptureStore.maxListedCaptures + 40)
        XCTAssertEqual(captures.captures(in: day, textLimit: 3).first?.text, "lin")
    }
}
