import XCTest
@testable import IronPetCore

final class TimeLedgerTests: XCTestCase {
    private var ledger: TimeLedger!
    private var clock: ActiveClock!
    private var privacy: CapturePrivacy!
    private var pipeline: CapturePipeline!
    private var source: FakeCaptureSource!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let slack = ActiveWindow(app: "com.tinyspeck.slackmacgap", appName: "Slack", title: "Ana")
    private let xcode = ActiveWindow(app: "com.apple.dt.Xcode", appName: "Xcode", title: "ironpet")

    override func setUp() {
        super.setUp()
        let database = Database.open(path: nil, migrations: CaptureStore.migrations + TimeLedger.migrations).database
        let store = CaptureStore(database: database)
        ledger = TimeLedger(database: database)
        clock = ActiveClock { [ledger] in ledger!.record($0) }
        privacy = CapturePrivacy()
        source = FakeCaptureSource()
        pipeline = CapturePipeline(privacy: privacy, store: store)
        pipeline.onWindow = { [clock] window, at in clock!.focus(window, at: at) }
    }

    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    /// Input every minute from `from` to `to`, with the window in front.
    private func work(_ window: ActiveWindow, from: Double, to: Double) {
        clock.focus(window, at: at(from))
        var minute = from
        while minute <= to {
            clock.input(at: at(minute))
            minute += 1
        }
    }

    private func minutes(_ groupBy: TimeLedger.GroupBy = .app, since: Double = 0, until: Double = 60) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: ledger.report(since: at(since), until: at(until), groupBy: groupBy).groups.map { ($0.name, $0.minutes) })
    }

    // S1
    func testTwoAppsAreCountedAndTheIdleTimeAfterThemIsNot() {
        work(slack, from: 0, to: 10)
        work(xcode, from: 10, to: 30)
        clock.tick(at: at(45))
        XCTAssertEqual(minutes(), ["Slack": 10, "Xcode": 20])
        XCTAssertEqual(ledger.report(since: at(0), until: at(60), groupBy: .app).totalSeconds, 30 * 60, accuracy: 1)
    }

    func testAShortQuietGapStaysInTheSpanAndALongOneDoesNot() {
        clock.focus(slack, at: at(0))
        clock.input(at: at(0))
        clock.input(at: at(4))
        clock.input(at: at(20))
        clock.input(at: at(21))
        clock.tick(at: at(40))
        XCTAssertEqual(minutes(), ["Slack": 5], "0 to 4, then a new span from 20 to 21")
    }

    func testKeepingTheDisplayAwakeCountsWithoutInput() {
        clock.focus(slack, at: at(0))
        clock.input(at: at(0))
        clock.setKeepAwake(true, at: at(1))
        clock.tick(at: at(31))
        clock.setKeepAwake(false, at: at(31))
        clock.tick(at: at(60))
        XCTAssertEqual(minutes(), ["Slack": 31], "the call counts, and the quiet time after it does not")
    }

    func testTheReportCutsASpanToTheRange() {
        work(slack, from: 0, to: 30)
        clock.tick(at: at(31))
        XCTAssertEqual(minutes(since: 10, until: 20), ["Slack": 10])
    }

    func testASpanThatIsStillOpenIsStoredAndGrowsInPlace() {
        clock.focus(slack, at: at(0))
        clock.input(at: at(0))
        clock.tick(at: at(2))
        XCTAssertEqual(minutes(until: 3), ["Slack": 2])
        clock.tick(at: at(3))
        XCTAssertEqual(ledger.spans(since: at(0), until: at(60)).count, 1)
        XCTAssertEqual(minutes(until: 4), ["Slack": 3])
    }

    // S2
    func testAnExcludedAppAndAPrivateWindowAreNeverCounted() throws {
        privacy.setExcluded(["com.example.secret"])
        let secret = CaptureApp(bundleId: "com.example.secret", name: "Secret")
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari")

        source.app = secret
        _ = pipeline.capture(app: secret, trigger: .idle, source: source, ocr: false, now: at(0))
        for minute in 0...10 { clock.input(at: at(Double(minute))) }

        source.app = safari
        source.title = "Bank - Private Browsing"
        source.url = "https://example.com/account"
        _ = pipeline.capture(app: safari, trigger: .idle, source: source, ocr: false, now: at(10))
        for minute in 10...20 { clock.input(at: at(Double(minute))) }
        clock.tick(at: at(30))

        XCTAssertEqual(ledger.spans(since: at(0), until: at(60)), [])
        XCTAssertEqual(minutes(.window), [:])
    }

    func testAWindowTitleIsRedactedLikeCaptureRedactsIt() {
        let window = ActiveWindow(app: "com.apple.Terminal", appName: "Terminal", title: "export key=ghp_abcdefghijklmnopqrstuvwxyz0123456789")
        XCTAssertFalse(window.title.contains("ghp_abcdefghijklmnopqrstuvwxyz0123456789"))
    }

    func testAnOrdinaryWindowGoesThroughTheSamePipelineAndIsCounted() {
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari")
        source.app = safari
        source.title = "Pull request"
        source.url = "https://github.com/acme/web/pull/4?token=abc"
        _ = pipeline.capture(app: safari, trigger: .idle, source: source, ocr: false, now: at(0))
        for minute in 0...5 { clock.input(at: at(Double(minute))) }
        clock.tick(at: at(5))
        XCTAssertEqual(minutes(.app), ["Safari": 5])
        XCTAssertEqual(ledger.spans(since: at(0), until: at(60)).first?.url?.contains("token") ?? true, false, "secrets are stripped from the address")
    }

    // S3
    func testNothingCountsWhileTheScreenIsLockedOrCaptureIsPaused() {
        clock.focus(slack, at: at(0))
        for minute in 0...5 { clock.input(at: at(Double(minute))) }

        clock.setBlocked(true, at: at(5))
        for minute in 6...15 { clock.input(at: at(Double(minute))) }
        clock.tick(at: at(15))
        XCTAssertEqual(minutes(), ["Slack": 5], "input while locked adds nothing")

        clock.setBlocked(false, at: at(16))
        XCTAssertEqual(minutes(until: 17), ["Slack": 5], "unlocking alone does not count until the user types")
        clock.input(at: at(16))
        clock.input(at: at(18))
        clock.tick(at: at(18))
        XCTAssertEqual(minutes(), ["Slack": 7], "5 before the lock and 2 after it")
    }

    func testAPauseOrLockOnThePrivacyObjectBlocksTheClock() {
        privacy.onBlockedChange = { [clock, privacy, t0] in clock!.setBlocked(privacy!.isBlocked(now: t0.addingTimeInterval(300)), at: t0.addingTimeInterval(300)) }
        clock.focus(slack, at: at(0))
        for minute in 0...5 { clock.input(at: at(Double(minute))) }
        privacy.pause(for: 3600, now: at(5))
        for minute in 6...10 { clock.input(at: at(Double(minute))) }
        clock.tick(at: at(10))
        XCTAssertEqual(minutes(), ["Slack": 5])
        privacy.resume()
        privacy.setScreenLocked(true)
        XCTAssertTrue(privacy.isBlocked())
    }

    // Groups
    func testWindowsAndProjectsGroupTheSameSpans() {
        let pr = ActiveWindow(app: "com.apple.Safari", appName: "Safari", title: "PR", url: "https://github.com/acme/web/pull/4")
        let other = ActiveWindow(app: "com.apple.Safari", appName: "Safari", title: "News", url: "https://example.org/news")
        work(pr, from: 0, to: 10)
        work(other, from: 10, to: 14)
        work(xcode, from: 14, to: 20)
        clock.tick(at: at(20))
        let rules = [Config.Review.ProjectRule(pattern: "github.com/acme/*", project: "Acme"), Config.Review.ProjectRule(pattern: "Xcode", project: "ironpet")]
        let byProject = Dictionary(uniqueKeysWithValues: ledger.report(since: at(0), until: at(60), groupBy: .project, rules: rules).groups.map { ($0.name, $0.minutes) })
        XCTAssertEqual(byProject, ["Acme": 10, "ironpet": 6, "No project": 4])
        XCTAssertEqual(minutes(.window)["github.com/acme/web/pull/4"], 10)
        XCTAssertEqual(ledger.report(since: at(0), until: at(60), groupBy: .app).groups.map(\.name), ["Safari", "Xcode"], "longest first")
    }

    func testAGlobPatternNeedsItsPrefixAndAPatternWithoutAStarMatchesWhatIsUnderIt() {
        XCTAssertTrue(TimeLedger.matches("github.com/acme/web", pattern: "github.com/acme/*"))
        XCTAssertFalse(TimeLedger.matches("github.com/other/web", pattern: "github.com/acme/*"))
        XCTAssertTrue(TimeLedger.matches("github.com/acme/web/pull/1", pattern: "github.com/acme"))
        XCTAssertFalse(TimeLedger.matches("github.com/acmeinc/web", pattern: "github.com/acme"))
        XCTAssertTrue(TimeLedger.matches("mail.example.com/inbox", pattern: "*example.com/*"))
    }

    // time_report
    func testTheToolReturnsMinutesAndRefusesBadInput() throws {
        work(slack, from: 0, to: 10)
        work(xcode, from: 10, to: 30)
        clock.tick(at: at(45))
        let store = CaptureStore(database: ledger.database)
        let now = at(60)
        guard case .success(let value) = ScreenMCP.call("time_report", ["since": "2h", "group_by": "app"], store: store, now: now) else { return XCTFail() }
        let result = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(result["total_minutes"] as? Int, 30)
        let groups = try XCTUnwrap(result["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.compactMap { $0["name"] as? String }, ["Xcode", "Slack"])
        XCTAssertEqual(groups.compactMap { $0["minutes"] as? Int }, [20, 10])
        guard case .failure = ScreenMCP.call("time_report", ["since": "2h", "group_by": "colour"], store: store, now: now) else { return XCTFail() }
        guard case .failure = ScreenMCP.call("time_report", [:], store: store, now: now) else { return XCTFail() }
        XCTAssertTrue(ScreenMCP.names.contains("time_report"))
    }

    func testPruneKeepsSpansAsLongAsCaptureRetention() {
        work(slack, from: 0, to: 5)
        clock.tick(at: at(6))
        XCTAssertEqual(ledger.prune(olderThanDays: 30, now: at(60)), 0)
        XCTAssertEqual(ledger.prune(olderThanDays: 30, now: at(60 + 31 * 24 * 60)), 1)
    }

    // S9, the schedule
    func testTheReviewDefaultsToFridayAtFourAndAnythingOutOfRangeIsClamped() {
        let defaults = Config.Review()
        XCTAssertTrue(defaults.enabled)
        XCTAssertEqual([defaults.weekday, defaults.hour, defaults.minute], [6, 16, 0])
        let clamped = Config.Review(enabled: false, weekday: 9, hour: 30, minute: -3, projectRules: [
            .init(pattern: " github.com/acme/* ", project: " Acme "), .init(pattern: "GitHub.com/acme/*", project: "Dup"), .init(pattern: "", project: "None"),
        ]).normalized()
        XCTAssertEqual([clamped.weekday, clamped.hour, clamped.minute], [7, 23, 0])
        XCTAssertFalse(clamped.enabled)
        XCTAssertEqual(clamped.projectRules, [.init(pattern: "github.com/acme/*", project: "Acme")])
    }
}
