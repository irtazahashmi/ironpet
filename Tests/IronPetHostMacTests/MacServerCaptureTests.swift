import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetMacServer

/// A window source with made-up text, in place of Accessibility.
private final class FakeSource: CaptureSource, @unchecked Sendable {
    var app = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 100)
    var title: String? = "Budget"
    var root = AXNode(role: "Window")
    private(set) var started = false
    private(set) var stopped = false
    private(set) var reads = 0

    func start(onSignal: @escaping (CaptureSignal) -> Void) { started = true }
    func stop() { stopped = true }
    var isTrusted: Bool { true }
    func frontmostApp() -> CaptureApp? { app }

    func readFocusedWindow(of app: CaptureApp, budget: CaptureReadBudget) -> WindowRead? {
        reads += 1
        return WindowRead(app: app, title: title, url: nil, root: root, windowID: 7)
    }

    func recognizeFocusedWindow(of app: CaptureApp, windowID: UInt32?) -> [String]? { nil }

    func show(_ lines: [String]) {
        root = AXNode(role: "Window", children: lines.map { AXNode(role: "StaticText", value: $0) })
    }
}

/// Screen history on the Mac server (S2, S3, S4), with the fake source and no permission prompt.
@MainActor
final class MacServerCaptureTests: XCTestCase {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-capture-\(UUID().uuidString)")
        // `Paths.root` reads this once, so a test never touches the real folder.
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1) }
        return root
    }()

    /// Noon today. This is the default clock, so a capture and the journal of today agree whatever time the test runs.
    private static let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!

    private var host: HostApp?
    private var capture: MacServerCapture?
    private let source = FakeSource()
    private var uptime: TimeInterval = 0
    private var clock = MacServerCaptureTests.noon

    override func setUp() async throws {
        _ = Self.root
        resetConfig()
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        capture = nil
        AgentRegistry.live = nil
        resetConfig()
    }

    private func resetConfig() {
        ConfigStore.shared.update {
            $0.screenCapture = Config.ScreenCapture()
            $0.review = Config.Review()
        }
    }

    private func dependencies() -> CaptureService.Dependencies {
        var deps = CaptureService.Dependencies()
        deps.makeSource = { [source] in source }
        deps.requestAccessibility = { false }
        deps.requestScreenRecording = { false }
        deps.accessibilityGranted = { true }
        deps.screenRecordingGranted = { false }
        deps.screenLocked = { false }
        deps.keepsDisplayAwake = { false }
        deps.now = { [unowned self] in clock }
        deps.uptime = { [unowned self] in uptime }
        return deps
    }

    private func start(enabled: Bool = true) async throws -> HostApp {
        ConfigStore.shared.update { $0.screenCapture.enabled = enabled }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Capture host", autoAllowPairing: true))
        let capture = MacServerCapture(dependencies: dependencies())
        app.add(HostApp.Extension(name: "capture", startup: { capture.start(on: $0) }, shutdown: { _ in capture.stop() }))
        try await app.start()
        host = app
        self.capture = capture
        try capture.service?.clearCaptures()
        return app
    }

    /// One capture, the way the Swift tests take one: a click, then the wait for it to settle.
    private func takeCapture(_ service: CaptureService) {
        service.queue.sync {
            service.receive(.click, at: uptime + 1)
            service.runDue(at: uptime + 1.3)
        }
        uptime += 10
    }

    private func get(_ app: HostApp, _ token: String, _ path: String) async throws -> (status: Int, body: String) {
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    private func desktopToken(_ app: HostApp) async throws -> String {
        try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "The desktop app", nodeID: nil, kind: .windows,
                              pollInterval: .milliseconds(50)).run().token
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: S2

    func testAChangedWindowIsStoredRedactedAndFoundByTheScreenRoutes() async throws {
        // The screen routes and the pause route read the real clock, so these captures must be stamped with it.
        clock = Date()
        let app = try await start()
        let service = try XCTUnwrap(capture?.service)
        service.queue.sync {}
        XCTAssertTrue(source.started)
        source.show(["The quarterly budget review is on Friday.", "Token sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789 stays here"])
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 1)

        let token = try await desktopToken(app)
        let search = try await get(app, token, "/v1/screen/search?q=quarterly")
        XCTAssertEqual(search.status, 200, search.body)
        XCTAssertTrue(search.body.contains("quarterly"), search.body)
        XCTAssertTrue(search.body.contains("Notes"), search.body)
        let stored = try XCTUnwrap(service.store.recent(limit: 1).first)
        XCTAssertFalse(stored.text.contains("sk-ant-api03"), "the key is redacted before it is stored")
        XCTAssertTrue(stored.text.contains("[redacted"), stored.text)
        let secret = try await get(app, token, "/v1/screen/search?q=abcdefghijklmnopqrstuvwxyz0123456789")
        XCTAssertFalse(secret.body.contains("abcdefghijklmnopqrstuvwxyz0123456789"), secret.body)

        // A changed window is a second capture, and the changes route lists both.
        source.show(["The quarterly budget review moved to Monday."])
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 2)
        let changes = try await get(app, token, "/v1/screen/changes")
        XCTAssertEqual(changes.status, 200, changes.body)
        XCTAssertTrue(changes.body.contains("Monday"), changes.body)

        let status = try await get(app, token, "/v1/screen/status")
        XCTAssertEqual(status.status, 200, status.body)
        XCTAssertTrue(status.body.contains("\"capture_count\":2") || status.body.contains("\"capture_count\" : 2"), status.body)
    }

    // MARK: S3

    func testWithTheSwitchOffNothingStartsAndNothingIsStored() async throws {
        let app = try await start(enabled: false)
        let service = try XCTUnwrap(capture?.service)
        service.queue.sync {}
        XCTAssertFalse(source.started)
        XCTAssertFalse(service.isRunning)
        source.show(["Should never be read"])
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 0)
        XCTAssertEqual(source.reads, 0)
        let status = try await get(app, try await desktopToken(app), "/v1/screen/status")
        XCTAssertEqual(status.status, 200, status.body)
    }

    func testTurningTheSwitchOnAndOffInSettingsStartsAndStopsTheSource() async throws {
        _ = try await start(enabled: false)
        let service = try XCTUnwrap(capture?.service)
        ConfigStore.shared.update { $0.screenCapture.enabled = true }
        try await waitUntil("capture starts") { service.isRunning }
        XCTAssertTrue(source.started)
        ConfigStore.shared.update { $0.screenCapture.enabled = false }
        try await waitUntil("capture stops") { !service.isRunning }
        XCTAssertTrue(source.stopped)
    }

    func testAPausedCaptureStoresNothingUntilItIsResumed() async throws {
        // The screen routes and the pause route read the real clock, so these captures must be stamped with it.
        clock = Date()
        let app = try await start()
        let service = try XCTUnwrap(capture?.service)
        let token = try await desktopToken(app)
        source.show(["Text while paused"])
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/screen/pause")))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"minutes":30}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(service.privacy.isPaused(now: clock))
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 0, "paused")
        try service.resume()
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 1, "resumed")
    }

    func testAnExcludedAppIsNeverStored() async throws {
        ConfigStore.shared.update { $0.screenCapture.excludedApps = ["com.example.notes"] }
        _ = try await start()
        let service = try XCTUnwrap(capture?.service)
        source.show(["Text of an app on the never-capture list"])
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 0)
        source.app = CaptureApp(bundleId: "com.example.mail", name: "Mail", pid: 101)
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 1, "another app is still captured")
    }

    // MARK: S4

    func testTheJournalReadsTheScreenTextAndTheTimeLedger() async throws {
        _ = try await start()
        let service = try XCTUnwrap(capture?.service)
        source.show(["Reviewing the harbour project plan"])
        takeCapture(service)
        ConfigStore.shared.update { $0.review.projectRules = [Config.Review.ProjectRule(pattern: "Notes", project: "Harbour")] }
        service.ledger.record(ActiveSpan(id: "s1", start: Self.noon.addingTimeInterval(-3_000), end: Self.noon, app: "com.example.notes", appName: "Notes",
                                         title: "Harbour plan"))

        var prompts: [String] = []
        var sources = JournalSources()
        MacServerCapture.journalSources(service, into: &sources)
        let journal = JournalService(store: JournalStore(database: service.store.database), sources: sources) { prompt, _ in
            prompts.append(prompt)
            return .success("Worked on the harbour plan in Notes.")
        }
        journal.now = { Self.noon.addingTimeInterval(3_600) }
        let day = JournalDay.key(Self.noon, calendar: .current)
        _ = await journal.write(day: day, mode: .final, force: true)
        let prompt = try XCTUnwrap(prompts.first)
        XCTAssertTrue(prompt.contains("Notes"), prompt)
        XCTAssertTrue(prompt.contains("harbour project plan") || prompt.contains("Harbour plan") || prompt.contains("Budget"), prompt)
        XCTAssertTrue(prompt.contains("Harbour"), "the ledger's time for the project is in the prompt: \(prompt)")

        // With the switch off the journal says that screen activity was not recorded, and sends no screen text.
        ConfigStore.shared.update { $0.screenCapture.enabled = false }
        var off = JournalSources()
        MacServerCapture.journalSources(service, into: &off)
        XCTAssertFalse(off.captureEnabled())
        XCTAssertTrue(off.ledger(DateInterval(start: Self.noon.addingTimeInterval(-7_200), end: Self.noon.addingTimeInterval(7_200))).isEmpty)
    }

    func testTheWeeklyReviewUsesTheLedgerAndItsAutomationFollowsTheSwitch() async throws {
        let app = try await start()
        let service = try XCTUnwrap(capture?.service)
        XCTAssertTrue(app.api.review.ledger === service.ledger)
        XCTAssertTrue(app.api.review.captureEnabled())
        let review = app.automationService.store.automations.first { $0.id == ReviewAPI.automationID }
        XCTAssertEqual(review?.enabled, true, "capture on and the review on")
        ConfigStore.shared.update { $0.screenCapture.enabled = false }
        try await waitUntil("the review automation follows the switch") {
            app.automationService.store.automations.first { $0.id == ReviewAPI.automationID }?.enabled == false
        }
        XCTAssertFalse(app.api.review.captureEnabled())
    }

    func testTheWritingStyleLearningRunsOnceADayAndOnlyWithCaptureOn() async throws {
        let app = try await start(enabled: false)
        let service = try XCTUnwrap(capture?.service)
        let rules = WritingStyleStore.shared
        try rules.setLastLearningRun(.distantPast)
        capture?.runWritingStyleLearningIfDue(app, service)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(rules.lastLearningRun(), .distantPast, "capture is off, so nothing is read and no run is recorded")

        ConfigStore.shared.update { $0.screenCapture.enabled = true }
        capture?.runWritingStyleLearningIfDue(app, service)
        try await waitUntil("the run is recorded") { rules.lastLearningRun() != .distantPast }
        let first = rules.lastLearningRun()
        capture?.runWritingStyleLearningIfDue(app, service)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(rules.lastLearningRun(), first, "not due again the same day")
    }

    func testTheHostsJournalMemoryAndInboxScanReadTheServersCaptures() async throws {
        let app = try await start()
        let service = try XCTUnwrap(capture?.service)
        source.show(["Planning the harbour project budget"])
        takeCapture(service)
        XCTAssertEqual(service.store.captureCount, 1)

        // The memory digest and the inbox scan get the stored screen text.
        XCTAssertEqual(app.hostJobs.reflector.captures().count, 1, "the memory reflector reads capture")
        XCTAssertEqual(app.hostJobs.scanner.captures().count, 1, "the inbox scan reads capture")

        // The journal the host built has capture and ledger sources, so its input holds the screen text and the time.
        let journal = app.hostJobs.journal
        XCTAssertTrue(journal.sources.captureEnabled())
        let day = JournalDay.key(Self.noon, calendar: .current)
        let range = try XCTUnwrap(JournalDay.interval(day, calendar: .current))
        XCTAssertEqual(journal.sources.captures(range).count, 1, "the journal reads the stored captures")
        ConfigStore.shared.update { $0.review.projectRules = [Config.Review.ProjectRule(pattern: "Notes", project: "Harbour")] }
        service.ledger.record(ActiveSpan(id: "s2", start: Self.noon.addingTimeInterval(-1_800), end: Self.noon, app: "com.example.notes",
                                         appName: "Notes", title: "Budget"))
        XCTAssertEqual(journal.sources.ledger(range).first?.name, "Harbour", "the journal reads the time ledger")
        let input = try XCTUnwrap(JournalBuilder.input(day: day, sources: journal.sources))
        XCTAssertTrue(input.screenRecorded)
        XCTAssertFalse(input.windows.isEmpty)
        XCTAssertFalse(input.times.isEmpty)
    }
}
