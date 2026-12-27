import Foundation
import IronPetCore
import IronPetKit

/// Fills a fresh `--test-mode` root with data for scripts/main_thread_bench.py. It uses the app's own APIs, so every row is one the app
/// would write itself. Nothing here runs unless the bench calls `/test/bench/seed` or `/test/bench/sync`.
@MainActor
enum BenchSeed {
    private static let dashboardScript = "export default class extends Dashboard { render(ctx) { return Text('bench'); } }"
    private static let firstNames = ["Ada", "Ben", "Cleo", "Dev", "Eli", "Fay", "Gus", "Hana", "Ivo", "Jun", "Kai", "Lena", "Max", "Nia", "Omar",
                                     "Pia", "Quin", "Ravi", "Sol", "Tess"]
    private static let lastNames = ["Archer", "Brooks", "Chen", "Duran", "Egan", "Frost", "Gray", "Hale", "Ito", "Joshi", "Kerr", "Lund", "Moss",
                                    "Nash", "Ortiz"]

    static func run(_ body: [String: Any], api: IronPetAPI, meetingsRoot: URL, reloadMeetings: () -> Void) -> [String: Any] {
        var result: [String: Any] = [:]
        let notifications = (body["notifications"] as? Int) ?? 0
        for i in 0..<notifications { addNotification(api, i) }
        result["notifications"] = notifications

        var dashboards = 0
        for i in 0..<((body["dashboards"] as? Int) ?? 0) {
            let request = CreateDashboardRequest(id: String(format: "bench-%03d", i), title: "Bench dashboard \(i)", script: dashboardScript)
            if (try? api.dashboards.create(request)) != nil { dashboards += 1 }
        }
        result["dashboards"] = dashboards

        var pages = 0
        let wanted = (body["memory"] as? Int) ?? 0
        let store = EntityMemoryStore.shared
        for i in 0..<wanted {
            let name = "\(firstNames[i % firstNames.count]) \(lastNames[(i / firstNames.count) % lastNames.count])\(i >= firstNames.count * lastNames.count ? " \(i)" : "")"
            guard case .success(let id) = store.noteMention(.init(name: name, type: .person), source: "bench") else { continue }
            pages += 1
            for fact in 0..<3 { _ = store.addClaim("\(name) prefers option \(fact) for review \(i)", to: id, source: "bench") }
        }
        result["memory"] = pages

        var meetings = 0
        let calendar = Calendar(identifier: .gregorian)
        let start = Date().addingTimeInterval(-40 * 86_400)
        for i in 0..<((body["meetings"] as? Int) ?? 0) {
            let date = calendar.date(byAdding: .hour, value: i * 20, to: start) ?? start
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmm"
            let folder = meetingsRoot.appendingPathComponent(formatter.string(from: date))
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let transcript = (0..<120).map { "[00:\(String(format: "%02d", $0 % 60))] Speaker \($0 % 3 + 1): line \($0) of meeting \(i), about the plan." }
                .joined(separator: "\n")
            do {
                try MeetingStore.writeTranscript(transcript, in: folder, date: date)
                try MeetingStore.writeSummary("# Meeting \(i)\n\nThe group talked about the plan.\n\n- Item one\n- Item two", in: folder, date: date)
                meetings += 1
            } catch {}
        }
        reloadMeetings()
        result["meetings"] = meetings
        return result
    }

    /// Writes `count` notifications and runs the reload that a pushed sync batch runs.
    static func sync(_ count: Int, api: IronPetAPI) -> [String: Any] {
        for i in 0..<count { addNotification(api, 10_000 + i) }
        api.syncedChanges()
        return ["ok": true, "changes": count]
    }

    /// Applies a push that edits the title of the first `count` seeded dashboards, from another node: the merge runs on the database's
    /// write queue, and then the reload a pushed sync batch runs (`IronPetAPI.syncedChanges`) writes the files.
    static func syncDashboards(_ count: Int, api: IronPetAPI) -> [String: Any] {
        guard let database = SyncFiles.shared?.database else { return ["ok": false, "error": "no change log"] }
        let peer = "bench-peer"
        let wall = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        let batch = (0..<count).map { i in
            Change(id: Change.id(node: peer, sequence: Int64(i + 1)), recordType: SyncLog.dashboard, recordID: String(format: "bench-%03d", i),
                   field: "title", op: .set, value: "\"Synced \(i)\"", version: FieldVersion(wallMs: wall, counter: i, node: peer),
                   nodeID: peer, agentID: nil)
        }
        Task { @MainActor in
            _ = try? await database.writeInBackground { try SyncLog.apply($0, batch) }
            api.syncedChanges()
        }
        return ["ok": true, "dashboards": count]
    }

    private static func addNotification(_ api: IronPetAPI, _ i: Int) {
        api.notifications.add(NotificationDraft(source: "bench-\(i % 12)", type: .other, title: "Bench notification \(i)",
                                                description: "Notification \(i). " + String(repeating: "Something happened that is worth reading. ", count: 6)))
    }

    /// A thread that reads like a long coding session: messages, replies with paragraphs, lists and code, and tool steps.
    static func thread(items count: Int) -> [ChatSession.Item] {
        let reply = """
        Here is what I found in the module.

        - The loader reads the file once and caches the result.
        - The cache is keyed by path, so two names for one file load twice.

        ```swift
        func load(_ path: String) -> Data? { cache[path] ?? read(path) }
        ```

        I would key the cache by the resolved path. Want me to change it?
        """
        var items: [ChatSession.Item] = []
        items.reserveCapacity(count)
        var turn = 0
        while items.count < count {
            items.append(.init(kind: .user("Question \(turn): why does the loader read the same file twice?")))
            if items.count < count { items.append(.init(kind: .tool("Read Sources/Loader\(turn % 40).swift", ok: true))) }
            if items.count < count { items.append(.init(kind: .assistant("Turn \(turn). " + reply))) }
            turn += 1
        }
        return items
    }
}
