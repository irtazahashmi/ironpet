import XCTest
@testable import IronPetCore

/// The screen history of a server that does not read its own screen: text and active time that desktop apps send, kept under the
/// computer's name. Runs on Linux and Windows too, so nothing here touches the screen or a global.
final class ClientCaptureServiceTests: XCTestCase {
    private var service: ClientCaptureService!
    private var config = Config.ScreenCapture(enabled: true)
    private var now = ClientCaptureServiceTests.wholeSecond()

    override func setUp() {
        super.setUp()
        let database = Database.open(path: nil, migrations: AppMigrations.all).database
        config = Config.ScreenCapture(enabled: true)
        now = Self.wholeSecond()
        service = ClientCaptureService(store: CaptureStore(database: database), config: { [unowned self] in config }, now: { [unowned self] in now })
    }

    /// The store keeps times as seconds since 1970 in a REAL column. Linux and Windows Foundation compare dates exactly, so the tests'
    /// clock is a whole second, which the column holds without loss.
    private static func wholeSecond() -> Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    private func capture(_ lines: [String], app: String = "com.example.notes", name: String = "Notes", title: String = "Budget", url: String? = nil,
                         input: [String] = [], at offset: TimeInterval = 0) -> ClientCapture {
        ClientCapture(app: app, appName: name, title: title, url: url, trigger: "idle", lines: lines, inputLines: input, at: now.addingTimeInterval(offset), redacted: true)
    }

    private func span(_ id: String = "s1", app: String = "com.example.notes", name: String = "Notes", from: TimeInterval = -600, to: TimeInterval = -60,
                      title: String = "Budget", url: String? = nil) -> ClientSpan {
        ClientSpan(id: id, start: now.addingTimeInterval(from), end: now.addingTimeInterval(to), app: app, appName: name, title: title, url: url)
    }

    // MARK: S1

    func testIngestedTextIsFoundByAppTimeAndComputer() throws {
        let result = try service.ingest([capture(["Hotel Aurora 184 EUR per night"], at: -30)], device: "Work laptop")
        XCTAssertEqual(result, ScreenIngestResult(stored: 1, unchanged: 0, skipped: 0))
        let hits = service.searchCaptures("Aurora", app: nil, since: nil, until: nil, limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.device, "Work laptop")
        XCTAssertEqual(hits.first?.appName, "Notes")
        XCTAssertEqual(hits.first?.at, now.addingTimeInterval(-30))
        XCTAssertEqual(service.recentCaptures(limit: 5, device: "work laptop").count, 1)
        XCTAssertEqual(service.recentCaptures(limit: 5, device: CaptureStore.thisComputer).count, 0)
    }

    func testTheMCPToolsFindIngestedText() throws {
        try service.ingest([capture(["Hotel Aurora 184 EUR per night"])], device: "Work laptop")
        guard case .success(let search) = service.callTool("screen_search", ["query": "Aurora"]) else { return XCTFail("screen_search failed") }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: search), as: UTF8.self)
        XCTAssertTrue(json.contains("Aurora") && json.contains("Work laptop"), json)
        guard case .success(let window) = service.callTool("screen_window", ["since": "2d", "device": "Work laptop"]) else { return XCTFail("screen_window failed") }
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: window), as: UTF8.self).contains("Aurora"))
    }

    @MainActor
    func testTheStatusFollowsTheSwitchAndThePause() async throws {
        service.refreshModel()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(service.model.running)
        XCTAssertTrue(service.model.accessibility, "a server that reads no screen needs no permission")
        try service.pause(for: 600)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(service.model.paused)
        try service.resume()
        config.enabled = false
        service.refreshModel()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(service.model.running)
        XCTAssertFalse(service.model.paused)
    }

    // MARK: S2

    func testWithCaptureOffNothingIsStoredAndEverythingCountsAsSkipped() throws {
        config.enabled = false
        XCTAssertFalse(service.takesClientCaptures)
        let result = try service.ingest([capture(["Hotel Aurora"]), capture(["Other"], title: "Other")], device: "Work laptop")
        XCTAssertEqual(result, ScreenIngestResult(stored: 0, unchanged: 0, skipped: 2))
        XCTAssertEqual(try service.ingest(spans: [span()], device: "Work laptop"), 0)
        XCTAssertEqual(service.store.captureCount, 0)
        XCTAssertTrue(service.ledger.spans(since: now.addingTimeInterval(-3600), until: now).isEmpty)
    }

    @MainActor
    func testTheScreenAPIAnswersThatCaptureIsOffWithoutAnError() async throws {
        config.enabled = false
        let api = ScreenAPI(control: service)
        let batch = try await api.ingest(captures: [capture(["Hotel Aurora"])], spans: [span()], device: "Work laptop")
        XCTAssertFalse(batch.enabled)
        XCTAssertEqual(batch.result.skipped, 1)
        XCTAssertEqual(batch.spansStored, 0)
        config.enabled = true
        let on = try await api.ingest(captures: [], spans: [span()], device: "Work laptop")
        XCTAssertTrue(on.enabled)
        XCTAssertEqual(on.spansStored, 1, "a call may carry spans and no captures")
        do {
            _ = try await api.ingest(captures: [], spans: [], device: "Work laptop")
            XCTFail("an empty call is refused")
        } catch {}
    }

    // MARK: S3

    func testTheNeverCaptureListThePasswordManagerAndPrivateWindowsAreSkipped() throws {
        config.excludedApps = ["com.example.secretchat"]
        let result = try service.ingest([
            capture(["made-up chat"], app: "com.example.secretchat", name: "Secret chat"),
            capture(["made-up vault"], app: "com.1password.1password", name: "1Password"),
            capture(["made-up private page"], app: "com.google.chrome", name: "Chrome", title: "Shopping - Incognito", url: "https://example.com"),
            capture(["made-up bank"], app: "com.apple.safari", name: "Safari", title: "Vault", url: "https://my.bitwarden.com/vault"),
            capture(["Visible marmalade line"]),
        ], device: "Work laptop")
        XCTAssertEqual(result, ScreenIngestResult(stored: 1, unchanged: 0, skipped: 4))
        XCTAssertEqual(service.store.search("made-up").count, 0)
        let spans = try service.ingest(spans: [
            span("a", app: "com.example.secretchat", name: "Secret chat"), span("b", app: "com.1password.1password", name: "1Password"),
            span("c", app: "com.google.chrome", name: "Chrome", title: "Shopping - Incognito", url: "https://example.com"),
            span("d", app: "com.apple.safari", name: "Safari", url: "https://my.bitwarden.com/vault"),
            span("e", app: "com.apple.safari", name: "Safari", url: nil),
            span("f"),
        ], device: "Work laptop")
        XCTAssertEqual(spans, 1, "only the plain app counts, and a browser span with no address fails closed")
    }

    func testSecretsAreRedactedAndAPauseStopsBoth() throws {
        try service.ingest([capture(["Token sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789 is here"])], device: "Work laptop")
        XCTAssertFalse(service.store.recent(limit: 1).first?.text.contains("abcdefghijklmnop") ?? true)
        try service.pause(for: 600)
        let paused = try service.ingest([capture(["After the pause"], title: "Later")], device: "Work laptop")
        XCTAssertEqual(paused.skipped, 1)
        XCTAssertEqual(try service.ingest(spans: [span()], device: "Work laptop"), 0)
    }

    // MARK: S5

    func testTheSameCaptureTwiceStoresOneRow() throws {
        let first = try service.ingest([capture(["Hotel Aurora 184 EUR per night"])], device: "Work laptop")
        let again = try service.ingest([capture(["Hotel Aurora 184 EUR per night"])], device: "Work laptop")
        XCTAssertEqual(first.stored, 1)
        XCTAssertEqual(again, ScreenIngestResult(stored: 0, unchanged: 1, skipped: 0))
        XCTAssertEqual(service.store.captureCount, 1)
    }

    func testASpanSentAgainWithALaterEndRewritesItsRow() throws {
        XCTAssertEqual(try service.ingest(spans: [span("s1", from: -600, to: -300)], device: "Work laptop"), 1)
        XCTAssertEqual(try service.ingest(spans: [span("s1", from: -600, to: -120)], device: "Work laptop"), 1)
        let spans = service.ledger.spans(since: now.addingTimeInterval(-3600), until: now)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans.first?.seconds, 480)
        XCTAssertEqual(spans.first?.device, "Work laptop")
    }

    // MARK: S7

    func testSpanTimesAreClampedOrDropped() throws {
        let day = ClientIngest.maxAge
        XCTAssertEqual(ClientIngest.clamped(span("future", from: 300, to: 900), now: now), nil, "starts in the future")
        XCTAssertEqual(ClientIngest.clamped(span("backwards", from: -60, to: -120), now: now), nil, "ends before it starts")
        XCTAssertEqual(ClientIngest.clamped(span("old", from: -day - 7200, to: -day - 3600), now: now), nil, "ended more than a day ago")
        let long = try XCTUnwrap(ClientIngest.clamped(span("long", from: -day - 3600, to: -60), now: now))
        XCTAssertEqual(long.start, now.addingTimeInterval(-day), "the start is cut to a day")
        let late = try XCTUnwrap(ClientIngest.clamped(span("late", from: -60, to: 30), now: now))
        XCTAssertEqual(late.end, now, "an end in the near future is the server's now")
        let result = try service.ingest(spans: [span("future", from: 300, to: 900), span("backwards", from: -60, to: -120), span("ok")], device: "Work laptop")
        XCTAssertEqual(result, 1)
        XCTAssertEqual(try service.ingest(spans: [ClientSpan(id: "", start: now.addingTimeInterval(-60), end: now, app: "a", appName: "A")], device: "x"), 0)
    }

    func testASpanKeepsARedactedTitleAndAStrippedAddress() throws {
        try service.ingest(spans: [span("s1", app: "com.google.chrome", name: "Chrome", title: "Key sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789",
                                        url: "https://example.com/page?token=abc123#frag")], device: "Work laptop")
        let stored = try XCTUnwrap(service.ledger.spans(since: now.addingTimeInterval(-3600), until: now).first)
        XCTAssertFalse(stored.title.contains("abcdefghijklmnop"))
        XCTAssertFalse(stored.url?.contains("abc123") ?? false)
    }

    // MARK: Ledger and journal (S6a)

    func testTheLedgerKeepsTheComputerAndAddsEveryComputersTime() throws {
        let own = ActiveSpan(id: "own", start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(-1800), app: "com.example.notes", appName: "Notes", title: "Budget")
        service.ledger.record(own)
        try service.ingest(spans: [span("s1", from: -1700, to: -800)], device: "Work laptop")
        let spans = service.ledger.spans(since: now.addingTimeInterval(-7200), until: now)
        XCTAssertEqual(spans.map(\.device), [nil, "Work laptop"], "an empty device is the server's own computer")
        let report = service.ledger.report(since: now.addingTimeInterval(-7200), until: now, groupBy: .app)
        XCTAssertEqual(report.groups.first?.name, "Notes")
        XCTAssertEqual(report.totalSeconds, 1800 + 900)
        let rules = [Config.Review.ProjectRule(pattern: "Notes", project: "Budget")]
        let byProject = service.ledger.report(since: now.addingTimeInterval(-7200), until: now, groupBy: .project, rules: rules)
        XCTAssertEqual(byProject.groups.first?.minutes, 45)
    }

    func testTheJournalNamesTheComputerEachWindowCameFromAndSplitsSameNamedWindows() throws {
        try service.ingest([capture(["Hotel Aurora 184 EUR per night"], at: -300)], device: "Work laptop")
        try service.ingest([capture(["Shopping list: oat milk"], at: -200)], device: nil)
        let range = DateInterval(start: now.addingTimeInterval(-3600), end: now)
        let captures = service.store.captures(in: range)
        XCTAssertEqual(captures.count, 2)
        let windows = JournalBuilder.windows(from: captures)
        XCTAssertEqual(windows.count, 2, "the same app and title on two computers are two windows")
        XCTAssertEqual(windows.map(\.device), ["Work laptop", nil])

        var sources = JournalSources()
        sources.captures = { _ in captures }
        sources.captureEnabled = { true }
        sources.ledger = { _ in [JournalTime(name: "Budget", minutes: 45)] }
        let input = try XCTUnwrap(JournalBuilder.input(day: "2027-01-15", sources: sources, calendar: utc()))
        XCTAssertEqual(input.times, [JournalTime(name: "Budget", minutes: 45)])
        let prompt = JournalPrompt.facts(JournalInput(day: "2027-01-15", screenRecorded: true, windows: windows, times: [JournalTime(name: "Budget", minutes: 45)]),
                                         calendar: utc()).joined(separator: "\n")
        XCTAssertTrue(prompt.contains("Notes on Work laptop: Budget"), prompt)
        XCTAssertTrue(prompt.contains(" Notes: Budget"), "the server's own windows keep their wording")
        XCTAssertFalse(prompt.contains("Notes on this computer"))
    }

    private func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // MARK: S6b

    func testASentMessageIngestedFromAnotherComputerFeedsTheWritingStyleLearning() async throws {
        let app = "com.tinyspeck.slackmacgap"
        for step in 0..<6 {
            let message = "sure, on it \(step)"
            // The message is typed, then the field empties and the message shows up in the page.
            // A field keeps one row, as on the Mac, so each message is in its own channel.
            let channel = "#channel-\(step)"
            try service.ingest([capture(["Ana: hello in \(channel)", "Ana: second line of \(channel)"], app: app, name: "Slack", title: channel, input: [message], at: Double(step * 20 - 200))], device: "Work laptop")
            try service.ingest([capture(["Ana: hello in \(channel)", "Ana: second line of \(channel)", "Me: \(message)"], app: app, name: "Slack", title: channel, input: [], at: Double(step * 20 - 195))], device: "Work laptop")
        }
        let sent = service.store.sentMessages(app: nil)
        XCTAssertEqual(sent.count, 6, "\(sent.map(\.text))")
        XCTAssertTrue(sent.allSatisfy { $0.text.hasPrefix("sure, on it") })
        XCTAssertEqual(service.sentScopes().map(\.scope), [.app(bundleId: app)])

        let rules = WritingStyleStore()
        let prompts = PromptLog()
        let runner: WritingStyleLearning.Runner = { prompt in
            prompts.add(prompt)
            return .success("- Answers in short plain sentences")
        }
        let report = await WritingStyleLearning.run(.init(capture: service.store, rules: rules, privacy: service.privacy, runner: runner, now: now))
        XCTAssertEqual(report.sentScopes, [.app(bundleId: app)])
        XCTAssertTrue(prompts.all.contains { $0.contains("sure, on it") })
        XCTAssertFalse(rules.rules().filter { $0.scope == .app(bundleId: app) }.isEmpty)
        try? rules.setLastLearningRun(.distantPast)
    }

    func testADraftThatNothingSentIsDiscardedAndWithCaptureOffNoScopesShow() throws {
        let app = "com.tinyspeck.slackmacgap"
        try service.ingest([capture(["Ana: hello"], app: app, name: "Slack", title: "#general", input: ["never sent"], at: 0)], device: "Work laptop")
        try service.ingest([capture(["Ana: hello"], app: app, name: "Slack", title: "#general", input: [], at: 10)], device: "Work laptop")
        try service.ingest([capture(["Ana: hello", "Ana: later"], app: app, name: "Slack", title: "#general", input: [], at: 400)], device: "Work laptop")
        XCTAssertTrue(service.store.sentMessages(app: nil).isEmpty)
        config.enabled = false
        XCTAssertTrue(service.sentScopes().isEmpty)
    }

    // MARK: Retention and clearing

    func testPruneAndClearTakeSpansAndCapturesTogether() throws {
        config.retentionDays = 7
        try service.ingest([capture(["Old text"], at: 0)], device: "Work laptop")
        try service.ingest(spans: [span("s1", from: -600, to: -60)], device: "Work laptop")
        now = now.addingTimeInterval(8 * 86_400)
        service.prune()
        XCTAssertEqual(service.store.captureCount, 0)
        XCTAssertTrue(service.ledger.spans(since: .distantPast, until: now).isEmpty)
        try service.ingest([capture(["New text"], at: 0)], device: "Work laptop")
        try service.ingest(spans: [span("s2", from: -600, to: -60)], device: "Work laptop")
        try service.clearCaptures()
        XCTAssertEqual(service.store.captureCount, 0)
        XCTAssertTrue(service.ledger.spans(since: .distantPast, until: now).isEmpty)
    }

    func testAMacLedgerRowFromBeforeTheColumnHasNoComputer() throws {
        let database = Database.open(path: nil, migrations: AppMigrations.all).database
        try database.write { try $0.execute("INSERT INTO time_span(id, start, end, app, app_name, title, url) VALUES('old', 100, 400, 'a', 'A', '', NULL)") }
        let spans = TimeLedger(database: database).spans(since: Date(timeIntervalSince1970: 0), until: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(spans.count, 1)
        XCTAssertNil(spans.first?.device)
    }
}

private final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []
    func add(_ prompt: String) { lock.withLock { prompts.append(prompt) } }
    var all: [String] { lock.withLock { prompts } }
}
