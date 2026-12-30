import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The extension a server that does not read its own screen registers: it attaches the screen history that desktop apps fill, and the
/// journal, the review and the writing style read it. It runs on every system, so it restores the shared config it changes.
@MainActor
final class HostClientCaptureTests: XCTestCase {
    private var host: HostApp?
    private var before = Config.ScreenCapture()
    private let capture = ClientHostCapture()

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-capture-\(UUID().uuidString)").path)
        }
        before = ConfigStore.shared.config.screenCapture
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        ConfigStore.shared.update { $0.screenCapture = before }
    }

    private func start() async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Capture host", autoAllowPairing: true))
        app.add(HostApp.Extension(name: "client-capture", startup: { [capture] host in capture.start(on: host) }, shutdown: { [capture] _ in capture.stop() }))
        try await app.start()
        host = app
        return app
    }

    func testTheReplyComposerGetsTheCaptureStoreAndPrivacyOfThisHost() async throws {
        let app = try await start()
        let got = try XCTUnwrap(app.replyComposer.capture, "reply drafts need the capture store of the host")
        XCTAssertTrue(got.privacy === capture.service?.privacy, "the composer checks with the same privacy as the capture")
    }

    func testTheHostKeepsWhatDesktopAppsSendAndTheJournalAndReviewReadIt() async throws {
        ConfigStore.shared.update { $0.screenCapture.enabled = true }
        let app = try await start()
        let screen = try XCTUnwrap(app.api.screen, "the extension attaches the screen history")
        let now = Date()
        let batch = try await screen.ingest(
            captures: [ClientCapture(app: "com.example.notes", appName: "Notes", title: "Trip", trigger: "idle", lines: ["Hotel Aurora 184 EUR per night"], at: now, redacted: true)],
            spans: [ClientSpan(id: "dev1:s1", start: now.addingTimeInterval(-900), end: now.addingTimeInterval(-60), app: "com.example.notes", appName: "Notes", title: "Trip")],
            device: "Work laptop")
        XCTAssertTrue(batch.enabled)
        XCTAssertEqual(batch.result.stored, 1)
        XCTAssertEqual(batch.spansStored, 1)
        let hits = try await screen.search(ScreenSearchRequest(query: "Aurora"))
        XCTAssertEqual(hits.first?.device, "Work laptop")

        let journal = try XCTUnwrap(app.api.journal?.service)
        let day = DateInterval(start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(60))
        XCTAssertEqual(journal.sources.captures(day).first?.device, "Work laptop")
        XCTAssertTrue(journal.sources.captureEnabled())
        XCTAssertEqual(journal.sources.ledger(day).first?.minutes, 14)
        XCTAssertNotNil(app.api.review.ledger, "the weekly review reads the ledger with the spans")
        XCTAssertEqual(app.api.review.ledger?.report(since: day.start, until: day.end, groupBy: .app).groups.first?.name, "Notes")
    }

    func testWithTheSwitchOffTheHostStoresNothingAndTheJournalSaysSo() async throws {
        ConfigStore.shared.update { $0.screenCapture.enabled = false }
        let app = try await start()
        let screen = try XCTUnwrap(app.api.screen)
        let now = Date()
        let batch = try await screen.ingest(
            captures: [ClientCapture(app: "com.example.notes", appName: "Notes", title: "Trip", trigger: "idle", lines: ["Hotel Aurora"], at: now, redacted: true)],
            spans: [], device: "Work laptop")
        XCTAssertFalse(batch.enabled)
        XCTAssertEqual(batch.result.stored, 0)
        let journal = try XCTUnwrap(app.api.journal?.service)
        XCTAssertFalse(journal.sources.captureEnabled())
        XCTAssertTrue(journal.sources.ledger(DateInterval(start: now.addingTimeInterval(-3600), end: now)).isEmpty)
    }

    /// The server that stores what a Windows or Linux desktop app sends starts the daily writing style run as the Mac server does.
    func testTheWritingStyleLearningRunsOnceADayAndOnlyWithCaptureOn() async throws {
        ConfigStore.shared.update { $0.screenCapture.enabled = false }
        let app = try await start()
        let history = try XCTUnwrap(capture.history)
        let rules = WritingStyleStore.shared
        try rules.setLastLearningRun(.distantPast)
        history.runWritingStyleLearningIfDue(app)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(rules.lastLearningRun(), .distantPast, "capture is off, so nothing is read and no run is recorded")

        ConfigStore.shared.update { $0.screenCapture.enabled = true }
        history.runWritingStyleLearningIfDue(app)
        for _ in 0..<50 where rules.lastLearningRun() == .distantPast { try await Task.sleep(nanoseconds: 100_000_000) }
        let first = rules.lastLearningRun()
        XCTAssertNotEqual(first, .distantPast, "the run is recorded")
        history.runWritingStyleLearningIfDue(app)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(rules.lastLearningRun(), first, "not due again the same day")
        // The clock: a run is due a day after the last one, and never when this process does not run jobs.
        let now = Date()
        XCTAssertFalse(WritingStyleLearning.isDue(lastRun: now, now: now.addingTimeInterval(WritingStyleLearning.interval - 1)))
        XCTAssertTrue(WritingStyleLearning.isDue(lastRun: now, now: now.addingTimeInterval(WritingStyleLearning.interval)))
        XCTAssertFalse(WritingStyleLearning.isDue(lastRun: nil, runsJobs: false))
    }
}
