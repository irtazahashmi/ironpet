import XCTest
@testable import IronPet
@testable import IronPetMacServer
@testable import IronPetCore

/// Screen captures, desktop control, usage and the Today brief, each driven only through `IronPetAPI`.
@MainActor
final class ScreenDesktopUsageTodayAPITests: XCTestCase {
    private var api: IronPetAPI!
    private var captures: CaptureStore!
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 100)

    override func setUp() async throws {
        api = APITestSupport.makeAPI()
        captures = CaptureFixtures.store()
        api.attach(capture: CaptureService(store: captures, config: { Config().screenCapture }))
    }

    // MARK: Screen

    func testSearchRecentAndTextOfStoredCaptures() async throws {
        _ = try captures.ingest(app: slack, title: "Ana (DM)", url: nil, trigger: .typingPause, lines: ["Can you review PR 4649 before lunch?"], now: Date().addingTimeInterval(-60))
        let screen = try XCTUnwrap(api.screen)
        let recent = await screen.recent(limit: 10)
        XCTAssertEqual(recent.count, 1)
        let hits = try await screen.search(ScreenSearchRequest(query: "4649"))
        XCTAssertEqual(hits.first?.appName, "Slack")
        let text = await screen.captureText(try XCTUnwrap(hits.first?.id))
        XCTAssertTrue(try XCTUnwrap(text).contains("PR 4649"))
        let miss = try await screen.search(ScreenSearchRequest(query: "nothing like this"))
        XCTAssertTrue(miss.isEmpty)
        do { _ = try await screen.search(ScreenSearchRequest(query: "  ")); XCTFail("searched for nothing") } catch {
            XCTAssertEqual((error as? APIError)?.code, .invalid)
        }
    }

    func testPauseResumeAndClear() throws {
        _ = try captures.ingest(app: slack, title: "x", url: nil, trigger: .typingPause, lines: ["hello world"], now: Date())
        let screen = try XCTUnwrap(api.screen)
        XCTAssertThrowsError(try screen.pause(for: 0)) { XCTAssertEqual(($0 as? APIError)?.code, .invalid) }
        try screen.pause(for: 600)
        screen.resume()
        screen.clear()
        XCTAssertEqual(captures.captureCount, 0)
    }

    func testTheScreenToolsReadTheSameStore() throws {
        _ = try captures.ingest(app: slack, title: "x", url: nil, trigger: .typingPause, lines: ["deploy blocked on review"], now: Date())
        let screen = try XCTUnwrap(api.screen)
        guard case .success(let value) = screen.callTool("screen_search", ["query": "deploy"]), let result = value as? [String: Any] else { return XCTFail("search failed") }
        XCTAssertEqual(result["count"] as? Int, 1)
        guard case .failure = screen.callTool("screen_window", [:]) else { return XCTFail("a window read without id or since should fail") }
    }

    // MARK: Desktop

    func testDesktopControlIsOffUntilTheSettingIsOn() async throws {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = IdleDesktopAX()
        deps.opener = IdleDesktopOpener()
        deps.enabled = { [unowned self] in api.settings.config.desktopControl.enabled }
        api.attach(desktop: DesktopService(deps))
        let desktop = try XCTUnwrap(api.desktop)
        XCTAssertFalse(desktop.enabled)
        do { try await desktop.press(ref: "e1"); XCTFail("pressed while off") } catch {
            XCTAssertEqual((error as? APIError)?.code, .unavailable)
        }
        api.settings.update { $0.desktopControl.enabled = true }
        XCTAssertTrue(desktop.enabled)
        do { try await desktop.press(ref: "e1"); XCTFail("pressed a missing element") } catch {
            XCTAssertEqual((error as? APIError)?.code, .failed)
        }
        if case .failure(let failure) = await desktop.callTool("desktop_status", [:]) { XCTAssertFalse(failure.message.isEmpty) }
    }

    // MARK: desktop_do

    private func desktopWithLoop(_ result: DesktopAgentResult?, tasks: Box<[String]> = Box([])) throws -> DesktopAPI {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = IdleDesktopAX()
        deps.opener = IdleDesktopOpener()
        deps.enabled = { true }
        api.attach(desktop: DesktopService(deps))
        api.settings.update { $0.desktopControl.enabled = true }
        let desktop = try XCTUnwrap(api.desktop)
        desktop.runTask = { task in tasks.value.append(task); return result }
        return desktop
    }

    final class Box<T> { var value: T; init(_ value: T) { self.value = value } }

    func testDesktopDoIsListedAndHandsTheTaskToTheLoop() async throws {
        XCTAssertTrue(DesktopMCP.names.contains("desktop_do"))
        XCTAssertTrue(MCPEndpoint.tools.contains { $0["name"] as? String == "desktop_do" })
        let tasks = Box<[String]>([])
        let done = DesktopAgentResult(kind: .done, path: "model", summary: "Merged.", actions: ["press"])
        let desktop = try desktopWithLoop(done, tasks: tasks)
        guard case .success(.value(let value)) = await desktop.callTool("desktop_do", ["task": " click Merge in the open PR "]) else { return XCTFail("not a success") }
        XCTAssertEqual(tasks.value, ["click Merge in the open PR"])
        XCTAssertEqual(value as? String, "Done. Merged.\nActions taken: press.")
    }

    func testDesktopDoReturnsABusyErrorWhileTheLoopHasARequest() async throws {
        let desktop = try desktopWithLoop(nil)
        guard case .failure(let failure) = await desktop.callTool("desktop_do", ["task": "scroll down"]) else { return XCTFail("started a second loop") }
        XCTAssertTrue(failure.message.contains("busy"), failure.message)
    }

    func testDesktopDoReturnsAnErrorWhileTheDesktopAgentWaitsForThisChat() async throws {
        let tasks = Box<[String]>([])
        let desktop = try desktopWithLoop(DesktopAgentResult(kind: .done, path: "model", summary: "x", actions: []), tasks: tasks)
        desktop.isAskingMain = { true }
        guard case .failure(let failure) = await desktop.callTool("desktop_do", ["task": "scroll down"]) else { return XCTFail("started a desktop task from the answering chat turn") }
        XCTAssertTrue(failure.message.contains("waiting for an answer"), failure.message)
        XCTAssertTrue(tasks.value.isEmpty, "no task started")
    }

    func testDesktopDoReportsAStopOrARefusalAsAnError() async throws {
        for (kind, words) in [(DesktopAgentResult.Kind.stopped, "stopped"), (.declined, "refused"), (.failed, "failed")] {
            let desktop = try desktopWithLoop(DesktopAgentResult(kind: kind, path: "model", summary: "x", actions: ["focus", "type"]))
            guard case .failure(let failure) = await desktop.callTool("desktop_do", ["task": "send it"]) else { return XCTFail("\(kind) reported as success") }
            XCTAssertTrue(failure.message.contains(words), failure.message)
            XCTAssertTrue(failure.message.contains("focus, type"), failure.message)
        }
    }

    func testDesktopDoNeedsDesktopControlAndATask() async throws {
        let desktop = try desktopWithLoop(DesktopAgentResult(kind: .done, path: "m", summary: "ok"))
        guard case .failure = await desktop.callTool("desktop_do", ["task": "  "]) else { return XCTFail("empty task ran") }
        api.settings.update { $0.desktopControl.enabled = false }
        guard case .failure(let off) = await desktop.callTool("desktop_do", ["task": "scroll down"]) else { return XCTFail("ran while off") }
        XCTAssertTrue(off.message.contains("is off"), off.message)
    }

    // MARK: Usage

    func testUsageSummaryTotalsRecordedRequests() throws {
        let usage = try XCTUnwrap(api.usage)
        usage.record(UsageEvent(at: Date(), feature: .chat, model: "opus", duration: 10, inputTokens: 100, outputTokens: 20, cost: 0.5, currency: "USD"))
        usage.record(UsageEvent(at: Date(), feature: .chat, model: "opus", duration: 5, inputTokens: 50, outputTokens: 10, cost: 0.25, currency: "USD"))
        // Writes happen on a background queue; the summary waits for them.
        let summary = try usage.summary(UsageRequest(days: 7))
        XCTAssertEqual(summary.rows.first?.requests, 2)
        XCTAssertEqual(summary.rows.first?.cost ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertThrowsError(try usage.summary(UsageRequest(days: 0))) { XCTAssertEqual(($0 as? APIError)?.code, .invalid) }
        let decoded = try JSONDecoder().decode(UsageSummary.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(decoded.rows.first?.model, "opus")
    }

    // MARK: Today

    func testAnEmptyBriefRoundTripsAsJSON() throws {
        let brief = api.today.brief(BriefRequest(kind: .brief))
        XCTAssertTrue(brief.isEmpty, "with no agents, alerts or meetings there is nothing to report")
        let decoded = try JSONDecoder().decode(Brief.self, from: JSONEncoder().encode(brief))
        XCTAssertEqual(decoded.kind, .brief)
    }
}
