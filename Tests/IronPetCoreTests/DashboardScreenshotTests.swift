import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `dashboards_screenshot`: the core part that renders a session of its own, and the MCP answer around a renderer the Mac attaches.
@MainActor
final class DashboardScreenshotTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-screenshot-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.stepDeadline = 0.5
        api.screenshotQuiet = .milliseconds(100)
        api.screenshotLimit = .seconds(1)
        return api
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.text, node.value, node.label].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private func call(_ api: DashboardsAPI?, _ args: [String: Any]) async throws -> (content: [[String: Any]], isError: Bool) {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                               "params": ["name": "dashboards_screenshot", "arguments": args]])
        let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, dashboards: api)
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        return (result["content"] as? [[String: Any]] ?? [], result["isError"] as? Bool ?? false)
    }

    private let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    private func fakePicture(_ request: DashboardPictureRequest) -> DashboardPicture {
        DashboardPicture(data: pngHeader + Data(count: 16), width: Int(request.width) * 2, height: 100, scale: 2)
    }

    // MARK: S1

    func testTheToolAnswersWithAnImageAndTheFileItWasSavedTo() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Board", script: #"export default function (ctx) { return Column([Heading("Board")]); }"#))
        var seen: DashboardPictureRequest?
        api.pictureRenderer = { [self] request in seen = request; return fakePicture(request) }
        let answer = try await call(api, ["id": made.id, "width": 500, "appearance": "dark"])
        XCTAssertFalse(answer.isError)
        XCTAssertEqual(answer.content.first?["type"] as? String, "image")
        XCTAssertEqual(answer.content.first?["mimeType"] as? String, "image/png")
        XCTAssertEqual(seen?.width, 500)
        XCTAssertEqual(seen?.appearance, "dark")
        XCTAssertEqual(seen?.root.type, "column")
        let caption = try XCTUnwrap(answer.content.last?["text"] as? String)
        let path = try XCTUnwrap(caption.components(separatedBy: "Saved to ").last?.components(separatedBy: ".png").first).appending(".png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), caption)
    }

    // MARK: S3

    func testAScriptThatThrowsAnswersWithItsErrorAndNoImage() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Broken", script: #"export default function (ctx) { throw new Error("boom in view"); }"#))
        api.pictureRenderer = { _ in XCTFail("the renderer ran for a failed script"); throw APIError.invalid("unreachable") }
        let answer = try await call(api, ["id": made.id])
        XCTAssertTrue(answer.isError)
        XCTAssertFalse(answer.content.contains { $0["type"] as? String == "image" })
        XCTAssertTrue((answer.content.first?["text"] as? String ?? "").contains("boom in view"), "\(answer.content)")
    }

    // MARK: S5

    func testTheWindowsInstanceKeepsItsStateAndTheScreenshotSessionCloses() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; }
              render(ctx) { return Column([Stat({ label: "n", value: String(this.n) }),
                Button({ label: "Add", onClick: (cx) => { this.n += 1; cx.notify(); } })]); }
            }
            """
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: script))
        let opened = try await api.view(made.id, session: DashboardsAPI.macSession)
        let button = try XCTUnwrap(opened.root?.children?.first { $0.type == "button" }?.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: button))
        let shown = try await api.snapshotView(made.id)
        XCTAssertEqual(texts(try XCTUnwrap(shown.root)).first { Int($0) != nil }, "0", "the picture has its own instance")
        let window = try await api.view(made.id, session: DashboardsAPI.macSession)
        XCTAssertEqual(texts(try XCTUnwrap(window.root)).first { Int($0) != nil }, "1")
        XCTAssertEqual(api.openInstances, 1, "only the window's instance is open; the screenshot instance is closed")
        api.close(made.id)
        XCTAssertEqual(api.openInstances, 0)
    }

    func testTheScreenshotWaitsForAnAsyncInitToFinish() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.label = "loading"; cx.timer.after(50, (cx) => { this.label = "loaded"; cx.notify(); }); }
              render(ctx) { return Column([Heading(this.label)]); }
            }
            """
        api.minTimerMilliseconds = 10
        api.screenshotLimit = .seconds(5)
        let made = try api.create(CreateDashboardRequest(title: "Async", script: script))
        let shown = try await api.snapshotView(made.id)
        let drawn = texts(try XCTUnwrap(shown.root))
        XCTAssertTrue(drawn.contains("loaded"), "\(drawn)")
        XCTAssertEqual(api.openInstances, 0)
    }

    func testTheScreenshotWaitsForAnOverdueTimerThatRunsLong() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) {
                this.label = "loading";
                cx.timer.after(10, (cx) => {
                  const end = Date.now() + 250; while (Date.now() < end) {}
                  this.label = "loaded"; cx.notify();
                });
              }
              render(ctx) { return Column([Heading(this.label)]); }
            }
            """
        api.minTimerMilliseconds = 10
        api.screenshotQuiet = .milliseconds(100)
        api.screenshotLimit = .seconds(5)
        api.stepDeadline = 2
        let made = try api.create(CreateDashboardRequest(title: "Slow", script: script))
        let shown = try await api.snapshotView(made.id)
        let drawn = texts(try XCTUnwrap(shown.root))
        XCTAssertTrue(drawn.contains("loaded"), "\(drawn)")
        XCTAssertEqual(api.openInstances, 0)
    }

    func testTheScreenshotDoesNotWaitForATimerDueLater() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { cx.timer.every(3000, (cx) => {}); }
              render(ctx) { return Column([Heading("steady")]); }
            }
            """
        api.minTimerMilliseconds = 10
        api.screenshotQuiet = .milliseconds(100)
        api.screenshotLimit = .seconds(5)
        let made = try api.create(CreateDashboardRequest(title: "Every", script: script))
        let started = ContinuousClock.now
        _ = try await api.snapshotView(made.id)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertEqual(api.openInstances, 0)
    }

    // MARK: S6

    func testTheDataArgumentChangesOnlyThePicture() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Range", script: #"export default function (ctx) { return Column([Heading(String(ctx.data.range))]); }"#))
        try api.store.setData(made.id, ["range": "month"])
        let shown = try await api.snapshotView(made.id, dataOverlay: ["range": "week"])
        XCTAssertTrue(texts(try XCTUnwrap(shown.root)).contains("week"))
        XCTAssertEqual(api.store.data(made.id)["range"] as? String, "month")
        let saved = try api.data(made.id)
        XCTAssertTrue(saved.data.contains("month"))
        XCTAssertFalse(saved.data.contains("week"))
    }

    // MARK: S7

    func testWithoutARendererTheToolSaysSo() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Board", script: #"export default function (ctx) { return Column([Heading("Board")]); }"#))
        let answer = try await call(api, ["id": made.id])
        XCTAssertTrue(answer.isError)
        XCTAssertEqual(answer.content.first?["text"] as? String, "dashboard screenshots are not available on this host")
    }

    func testTheToolIsListedAndReadOnlyForTheChatAgent() {
        XCTAssertTrue(DashboardMCP.names.contains("dashboards_screenshot"))
        XCTAssertTrue(ApprovalRules.ownTaskTools.contains("dashboards_screenshot"))
    }
}
