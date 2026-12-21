import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Times the work behind one redraw of a large class dashboard: the script's `render` plus decoding the tree, the change-log write of
/// the view, and a whole `DashboardsAPI.view`. Skipped unless `IRONPET_PERF=1`. The fixture is synthetic: a script plus about 115 KB of
/// data that draws more than a thousand nodes. `IRONPET_PERF_DASHBOARD=<folder>` loads `main.js` and `storage.json` from a folder instead.
@MainActor
final class DashboardRenderBenchmarkTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["IRONPET_PERF"] == "1", "set IRONPET_PERF=1 to run the benchmark")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-render-bench-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private static let syntheticScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.picked = null; }
          render(ctx) {
            const rows = (ctx.data.items || []).map((item) => Card({
              title: item.title,
              caption: item.caption,
              badge: String(item.count),
              onClick: () => { this.picked = item.id; },
              children: [Text(item.note), Button({ label: "Open", onClick: () => { this.picked = item.id; } })],
            }));
            return Column([Heading("Items"), ...rows]);
          }
        }
        """

    private static func syntheticData() -> [String: Any] {
        let items = (0..<450).map { i -> [String: Any] in
            ["id": i, "title": "Item number \(i) with a longer title", "caption": "Opened by someone on a day in the past, kept here as a caption",
             "count": i * 7, "note": "A note for item \(i) that is long enough to give the data a realistic size when 450 of them are saved."]
        }
        return ["items": items]
    }

    private func median(_ samples: [Double]) -> Double { samples.sorted()[samples.count / 2] }

    private func timed(runs: Int = 20, _ body: () async throws -> Void) async throws -> Double {
        try await body()
        var samples: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            try await body()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        return median(samples)
    }

    private func nodeCount(_ node: DashboardNode) -> Int { 1 + (node.children ?? []).reduce(0) { $0 + nodeCount($1) } }

    func testRenderTimes() async throws {
        let environment = ProcessInfo.processInfo.environment
        var script = Self.syntheticScript
        var data = Self.syntheticData()
        var source = "synthetic fixture"
        if let folder = environment["IRONPET_PERF_DASHBOARD"] {
            let url = URL(fileURLWithPath: folder)
            script = try String(contentsOf: url.appendingPathComponent("main.js"), encoding: .utf8)
            data = (try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("storage.json"))) as? [String: Any]) ?? [:]
            source = folder
        }
        let dataBytes = (try? JSONSerialization.data(withJSONObject: data).count) ?? 0

        let database = try Database(path: nil, migrations: AppMigrations.all)
        let log = SyncFiles(database: database)
        SyncFiles.shared = log
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        let api = DashboardsAPI(store: store)
        api.stepDeadline = 10
        _ = try store.create(id: "bench", manifest: DashboardManifest(title: "Bench", icon: "chart.bar", color: "green"), script: script)
        try store.setData("bench", data)

        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 10, minTimerMilliseconds: 50)
        try await instance.start(data: data)
        let version = store.snapshot("bench").version
        let rendered = try await instance.render(data: data, version: version)

        let render = try await timed { _ = try await instance.render(data: data, version: version) }
        // A different tree each time, so the log write is never the cheap skip of an identical view.
        var flip = 0
        let logWrite = try await timed {
            flip += 1
            var tree = rendered.root
            tree.text = "run \(flip)"
            _ = log.dashboardView("bench", root: tree)
        }
        let logSkip = try await timed { _ = log.dashboardView("bench", root: rendered.root) }
        // What the main actor pays for a log write now: the enqueue. The encode and the write run on the log's queue.
        let enqueue = try await timed {
            flip += 1
            var tree = rendered.root
            tree.text = "queued \(flip)"
            log.enqueueDashboardView("bench", root: tree)
        }
        log.waitForDashboardViews()
        let view = try await timed { _ = try await api.view("bench") }
        api.close("bench")

        print("""
            PERF render source=\(source) nodes=\(nodeCount(rendered.root)) dataBytes=\(dataBytes) median of 20, ms
            PERF   DashboardInstance.render (JS + decodeRendered): \(String(format: "%.1f", render))
            PERF   SyncFiles.dashboardView, tree changed:         \(String(format: "%.1f", logWrite))
            PERF   SyncFiles.dashboardView, same tree:            \(String(format: "%.1f", logSkip))
            PERF   enqueueDashboardView (main thread):            \(String(format: "%.1f", enqueue))
            PERF   DashboardsAPI.view (whole call):              \(String(format: "%.1f", view))
            """)
    }
}
