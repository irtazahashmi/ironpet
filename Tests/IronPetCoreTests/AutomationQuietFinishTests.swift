import XCTest
@testable import IronPetCore

/// `finish` is where a shell automation lands when it does not report to the chat. It must stay silent for a quiet output.
@MainActor
final class AutomationQuietFinishTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-quiet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func run(report: String?, quiet: Automation.QuietReplies?, output: String, code: Int32 = 0) async throws -> (notices: [AutomationNotice], history: String?) {
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let a = Automation(id: "sync", name: "Sync skills", trigger: .init(type: "interval", minutes: 15, clock: "wall"),
                           action: .init(type: "shell", command: "echo", quiet: quiet, report: report), createdBy: "user")
        let store = AutomationStore(paths: paths, defaults: { [a] }, watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: store, engine: engine)
        var notices: [AutomationNotice] = []
        service.notice = { notices.append($0) }
        service.runShell = { _, _ in CommandResult(code: code, stdout: output) }
        service.start()
        _ = await service.call("run_now", ["id": "sync"], by: "user")
        for _ in 0..<200 where service.history("sync", limit: 1).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        return (notices, service.history("sync", limit: 1).first?["output"])
    }

    func testAQuietOutputThatFallsThroughToFinishShowsNoBubble() async throws {
        let result = try await run(report: nil, quiet: "ok", output: "ok\n")
        XCTAssertTrue(result.notices.isEmpty)
        XCTAssertEqual(result.history, "no changes")
    }

    func testOtherOutputStillShowsTheBubble() async throws {
        let result = try await run(report: nil, quiet: "ok", output: "3 skills updated\n")
        XCTAssertEqual(result.notices.count, 1)
    }

    func testAFailureIsNeverQuiet() async throws {
        let result = try await run(report: nil, quiet: "ok", output: "ok", code: 1)
        XCTAssertEqual(result.notices.count, 1)
    }
}
