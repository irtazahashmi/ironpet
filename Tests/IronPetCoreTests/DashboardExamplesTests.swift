import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The Inbox and Alerts examples in `web/content/docs/dashboards.md`, run as written. The test reads the page, so a change to an example
/// there is a change to what runs here.
@MainActor
final class DashboardExamplesTests: XCTestCase {
    /// The Mac and the iPhone draw these node types with the same `DashboardNodeView`. A type outside the list would be skipped.
    static let drawnTypes: Set<String> = ["column", "row", "card", "text", "stat", "list", "item", "table", "chart", "button", "markdown", "web",
                                          "terminal", "divider", "spacer", "textfield", "search", "toggle", "picker", "datepicker", "stepper",
                                          "slider", "image", "progress", "sheet"]

    /// The state the fake host holds, so a write shows in the next read the way it does in the app.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var inbox: [[String: Any]] = [
            ["id": "i1", "title": "Reply to the landlord", "notes": "Ask about **the lease**.\n\n- sign\n- scan", "created": "2026-12-01T09:00:00Z",
             "due": "2026-12-20", "source": "Weekly review"],
            ["id": "i2", "title": "Fix the login test", "notes": "", "created": "2026-12-02T09:00:00Z", "source": "meeting", "url": "https://example.com/pr/7"],
            ["id": "i3", "title": "Book flights", "notes": "Before the login page goes away", "created": "2026-12-03T09:00:00Z", "source": "meeting"],
        ]
        private var alerts: [[String: Any]] = [
            ["id": "a1", "title": "CI failed on main", "subtitle": "ironpet build 4812", "label": "CI", "created": "2026-12-10T08:30:00Z", "url": "https://example.com/ci/4812"],
            ["id": "a2", "title": "Review requested", "subtitle": "ironpet#901", "label": "Review", "created": "2026-12-10T09:30:00Z"],
            ["id": "a3", "title": "CI passed on dev", "subtitle": "ironpet build 4813", "label": "CI", "created": "2026-12-10T10:30:00Z"],
        ]
        private(set) var calls: [String] = []

        func read(_ name: String) -> Any {
            lock.lock(); defer { lock.unlock() }
            return name == "inbox" ? inbox : alerts
        }

        func write(_ op: String, _ id: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            calls.append("\(op):\(id)")
            inbox.removeAll { $0["id"] as? String == id }
            return nil
        }

        func change(_ op: String, _ id: String, _ fields: [String: Any]) throws -> Any {
            lock.lock(); defer { lock.unlock() }
            calls.append("\(op):\(id):\(fields.keys.sorted().joined(separator: ","))")
            switch op {
            case "inboxEdit":
                guard let index = inbox.firstIndex(where: { $0["id"] as? String == id }) else { return false }
                for (key, value) in fields { inbox[index][key] = value }
            case "inboxAdd":
                inbox.append(["id": "new", "title": fields["title"] as? String ?? "", "notes": fields["notes"] as? String ?? "",
                              "created": "2026-12-11T09:00:00Z", "source": "You"])
                return ["id": "new"]
            case "alertDismiss":
                alerts.removeAll { $0["id"] as? String == id }
            default: break
            }
            return true
        }

        var inboxTitles: [String] { lock.lock(); defer { lock.unlock() }; return inbox.compactMap { $0["title"] as? String } }
        var alertIDs: [String] { lock.lock(); defer { lock.unlock() }; return alerts.compactMap { $0["id"] as? String } }
    }

    private func source(_ heading: String, language: String = "js") throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("web/content/docs/dashboards.md")
        let page = try String(contentsOf: file, encoding: .utf8)
        let section = try XCTUnwrap(page.components(separatedBy: "### \(heading)\n").dropFirst().first, "no section \(heading)")
        let fence = "```\(language)\n"
        let block = try XCTUnwrap(section.components(separatedBy: fence).dropFirst().first, "no \(language) block in \(heading)")
        return try XCTUnwrap(block.components(separatedBy: "\n```").first)
    }

    private func start(_ heading: String, allowed: Set<String>, world: World, confirm: Bool = true) async throws -> DashboardInstance {
        let host = DashboardRuntime.Host(read: { world.read($0) }, write: { world.write($0, $1) }, change: { try world.change($0, $1, $2) },
                                         confirm: { _ in confirm })
        answer = confirm
        let instance = DashboardInstance(script: try source(heading), allowed: allowed, host: host, stepDeadline: 5, minTimerMilliseconds: 50)
        try await instance.start(data: [:])
        return instance
    }

    private func all(_ node: DashboardNode) -> [DashboardNode] { [node] + (node.children ?? []).flatMap(all) }

    private func first(_ type: String, in node: DashboardNode, where match: (DashboardNode) -> Bool = { _ in true }) -> DashboardNode? {
        all(node).first { $0.type == type && match($0) }
    }

    private func texts(_ node: DashboardNode) -> [String] {
        all(node).flatMap { [$0.text, $0.label, $0.caption].compactMap { $0 } }
    }

    private func titles(_ node: DashboardNode) -> [String] {
        all(node).filter { $0.type == "item" }.compactMap(\.text)
    }

    /// Compares the tree with `Tests/DashboardExampleFixtures/<name>.json`, which the iPhone test decodes and draws. Run with
    /// `UPDATE_DASHBOARD_FIXTURES=1` to rewrite the files after a deliberate change to an example.
    private func fixture(_ name: String, _ root: DashboardNode, file: StaticString = #filePath, line: UInt = #line) throws {
        let directory = URL(fileURLWithPath: "\(file)").deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DashboardExampleFixtures")
        let url = directory.appendingPathComponent("\(name).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let text = String(decoding: try encoder.encode(root), as: UTF8.self) + "\n"
        if ProcessInfo.processInfo.environment["UPDATE_DASHBOARD_FIXTURES"] != nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let saved = try? String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(saved, text, "\(name).json is out of date: rerun with UPDATE_DASHBOARD_FIXTURES=1", file: file, line: line)
    }

    /// What `canGoBack()` returned after the last draw.
    private var canGoBack = false

    private func draw(_ instance: DashboardInstance) async throws -> DashboardNode {
        let view = try await instance.render(data: [:])
        canGoBack = view.canGoBack
        let types = Set(all(view.root).map(\.type))
        XCTAssertTrue(types.isSubset(of: Self.drawnTypes), "a node type the phone skips: \(types.subtracting(Self.drawnTypes))")
        // The wire carries the tree to the phone: it must survive a round trip unchanged.
        let data = try JSONEncoder().encode(view.root)
        XCTAssertEqual(try JSONDecoder().decode(DashboardNode.self, from: data), view.root)
        return view.root
    }

    @discardableResult
    private func tap(_ instance: DashboardInstance, _ node: DashboardNode?, value: String? = nil, _ what: String) async throws -> DashboardNode {
        try await run(instance, try XCTUnwrap(node?.action, "nothing to tap: \(what)"), value: value)
    }

    /// Runs the handler of an item action and draws again.
    @discardableResult
    private func swipe(_ instance: DashboardInstance, _ item: DashboardNode, _ label: String) async throws -> DashboardNode {
        try await run(instance, try XCTUnwrap(item.actions?.first { $0.label == label }?.action, "no action \(label)"), value: nil)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// What the person answers when a handler asks `ironpet.confirm`.
    private var answer = true

    /// Runs the handler and, when it asks a question, answers it: the script waits for the person.
    private func run(_ instance: DashboardInstance, _ handler: String, value: String?) async throws -> DashboardNode {
        let finished = Flag()
        let click = Task { () -> DashboardRuntime.Clicked in
            defer { finished.set() }
            return try await instance.click(handler: handler, value: value)
        }
        let end = Date().addingTimeInterval(5)
        while Date() < end, !finished.isSet {
            if let question = instance.pendingConfirm { instance.answer(id: question.id, answer); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await click.value
        return try await draw(instance)
    }

    private func button(_ label: String, in root: DashboardNode) -> DashboardNode? { first("button", in: root) { $0.label == label } }

    // MARK: S4

    func testBothExamplesCarryAManifestThatNamesTheirCapabilities() throws {
        for (heading, read, write) in [("Example: Inbox", "inbox", "inbox"), ("Example: Alerts", "alerts", "alerts")] {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try source(heading, language: "json").utf8)) as? [String: Any])
            let capabilities = try XCTUnwrap(object["capabilities"] as? [String: [String]])
            XCTAssertEqual(capabilities["read"], [read], heading)
            XCTAssertEqual(capabilities["write"], [write], heading)
        }
    }

    func testBothExamplesCreateAsADashboardThroughTheAPI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-examples-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        for heading in ["Example: Inbox", "Example: Alerts"] {
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try source(heading, language: "json").utf8)) as? [String: Any])
            let made = try api.create(CreateDashboardRequest(title: manifest["title"] as? String ?? "", icon: manifest["icon"] as? String,
                                                             color: manifest["color"] as? String, script: try source(heading)))
            XCTAssertEqual(made.title, manifest["title"] as? String)
        }
    }

    // MARK: S1

    func testInboxSearchOpenEditAndDoneThroughTheInboxCalls() async throws {
        let world = World()
        let instance = try await start("Example: Inbox", allowed: ["read:inbox", "write:inbox"], world: world)
        defer { instance.close() }

        var root = try await draw(instance)
        try fixture("inbox-list", root)
        XCTAssertEqual(titles(root), ["Reply to the landlord", "Fix the login test", "Book flights"])

        // Search matches the title and the notes.
        root = try await tap(instance, first("search", in: root), value: "login", "search")
        XCTAssertEqual(titles(root), ["Fix the login test", "Book flights"])
        root = try await tap(instance, first("search", in: root), value: "lease", "search")
        XCTAssertEqual(titles(root), ["Reply to the landlord"])
        root = try await tap(instance, first("search", in: root), value: "zzz", "search")
        XCTAssertTrue(texts(root).contains("No item matches"))
        root = try await tap(instance, first("search", in: root), value: "", "search")

        // Filter by source.
        root = try await tap(instance, first("picker", in: root), value: "Weekly review", "source filter")
        XCTAssertEqual(titles(root), ["Reply to the landlord"])
        root = try await tap(instance, first("picker", in: root), value: "All", "source filter")

        // Open an item: the detail page shows the title and the notes as markdown, and can go back.
        root = try await tap(instance, first("item", in: root) { $0.text == "Reply to the landlord" }, "open item")
        try fixture("inbox-detail", root)
        XCTAssertTrue(titles(root).isEmpty, "the detail page replaces the list")
        XCTAssertEqual(first("markdown", in: root)?.text, "Ask about **the lease**.\n\n- sign\n- scan")
        XCTAssertTrue(texts(root).contains("Reply to the landlord"))
        XCTAssertTrue(canGoBack, "the detail page must offer the back gesture")

        // Edit the title in the sheet and save: the data changes through inboxEdit.
        root = try await tap(instance, button("Edit", in: root), "edit")
        try fixture("inbox-edit", root)
        let sheet = try XCTUnwrap(first("sheet", in: root), "the form opens in a sheet")
        XCTAssertEqual(first("textfield", in: sheet)?.value, "Reply to the landlord")
        root = try await tap(instance, first("textfield", in: sheet), value: "Reply to the landlord today", "title field")
        root = try await tap(instance, button("Save", in: root), "save")
        XCTAssertNil(first("sheet", in: root), "saving closes the sheet")
        XCTAssertTrue(world.calls.contains("inboxEdit:i1:notes,title"), "\(world.calls)")
        XCTAssertEqual(world.inboxTitles.first, "Reply to the landlord today")
        XCTAssertTrue(texts(root).contains("Reply to the landlord today"), "the page shows the edit")

        // Done: the item leaves the inbox and the page returns to the list.
        root = try await tap(instance, button("Done", in: root), "done")
        XCTAssertEqual(world.calls.last, "inboxDone:i1")
        XCTAssertEqual(titles(root), ["Fix the login test", "Book flights"])
        XCTAssertFalse(canGoBack)
    }

    func testInboxRemoveAsksFirstAndAddCreatesAnItem() async throws {
        let declined = World()
        var instance = try await start("Example: Inbox", allowed: ["read:inbox", "write:inbox"], world: declined, confirm: false)
        var root = try await draw(instance)
        var item = try XCTUnwrap(first("item", in: root) { $0.text == "Book flights" })
        try await swipe(instance, item, "Remove")
        XCTAssertEqual(declined.inboxTitles.count, 3, "a declined question removes nothing")
        instance.close()

        let accepted = World()
        instance = try await start("Example: Inbox", allowed: ["read:inbox", "write:inbox"], world: accepted)
        defer { instance.close() }
        root = try await draw(instance)
        item = try XCTUnwrap(first("item", in: root) { $0.text == "Book flights" })
        root = try await swipe(instance, item, "Remove")
        XCTAssertEqual(accepted.calls, ["inboxRemove:i3"])
        XCTAssertEqual(titles(root), ["Reply to the landlord", "Fix the login test"])

        root = try await tap(instance, button("Add", in: root), "add")
        root = try await tap(instance, first("textfield", in: root), value: "Water the plants", "title field")
        root = try await tap(instance, button("Save", in: root), "save")
        XCTAssertEqual(accepted.calls.last, "inboxAdd::notes,title")
        XCTAssertEqual(titles(root).last, "Water the plants")
    }

    func testInboxBackLeavesTheDetailPage() async throws {
        let instance = try await start("Example: Inbox", allowed: ["read:inbox", "write:inbox"], world: World())
        defer { instance.close() }
        var root = try await draw(instance)
        root = try await tap(instance, first("item", in: root) { $0.text == "Fix the login test" }, "open item")
        XCTAssertTrue(texts(root).contains("Open link"), "an item with a link offers it")
        try await instance.back()
        root = try await draw(instance)
        XCTAssertEqual(titles(root).count, 3)
    }

    // MARK: S2

    func testAlertsFilterOpenAndDismiss() async throws {
        let world = World()
        let instance = try await start("Example: Alerts", allowed: ["read:alerts", "write:alerts"], world: world)
        defer { instance.close() }

        var root = try await draw(instance)
        try fixture("alerts-list", root)
        XCTAssertEqual(titles(root), ["CI failed on main", "Review requested", "CI passed on dev"])

        root = try await tap(instance, first("picker", in: root), value: "CI", "label filter")
        XCTAssertEqual(titles(root), ["CI failed on main", "CI passed on dev"])
        root = try await tap(instance, first("search", in: root), value: "4813", "search")
        XCTAssertEqual(titles(root), ["CI passed on dev"])
        root = try await tap(instance, first("search", in: root), value: "", "search")

        // Open the alert, then dismiss it from the detail page.
        root = try await tap(instance, first("item", in: root) { $0.text == "CI failed on main" }, "open alert")
        try fixture("alerts-detail", root)
        XCTAssertTrue(texts(root).contains("ironpet build 4812"))
        XCTAssertTrue(texts(root).contains("Received 2026-12-10 08:30 UTC"))
        XCTAssertNotNil(button("Open", in: root), "an alert with a link offers it")
        root = try await tap(instance, button("Dismiss", in: root), "dismiss")
        XCTAssertEqual(world.calls, ["alertDismiss:a1:"])
        XCTAssertEqual(world.alertIDs, ["a2", "a3"])
        XCTAssertEqual(titles(root), ["CI passed on dev"], "the list is back, and the CI filter stays")
    }

    func testAlertsSwipeActionDismissesAndClearAllAsksFirst() async throws {
        let declined = World()
        var instance = try await start("Example: Alerts", allowed: ["read:alerts", "write:alerts"], world: declined, confirm: false)
        var root = try await draw(instance)
        try await tap(instance, button("Clear all", in: root), "clear all")
        XCTAssertEqual(declined.alertIDs.count, 3, "a declined question dismisses nothing")
        instance.close()

        let world = World()
        instance = try await start("Example: Alerts", allowed: ["read:alerts", "write:alerts"], world: world)
        defer { instance.close() }
        root = try await draw(instance)
        let item = try XCTUnwrap(first("item", in: root) { $0.text == "Review requested" })
        root = try await swipe(instance, item, "Dismiss")
        XCTAssertEqual(world.alertIDs, ["a1", "a3"])
        root = try await tap(instance, button("Clear all", in: root), "clear all")
        XCTAssertEqual(world.alertIDs, [])
        XCTAssertTrue(texts(root).contains("No alerts"))
        XCTAssertNil(button("Clear all", in: root))
    }

    // MARK: Capabilities

    func testWithoutItsCapabilitiesAnExampleShowsTheErrorAndChangesNothing() async throws {
        let world = World()
        let instance = try await start("Example: Alerts", allowed: ["read:alerts"], world: world)
        defer { instance.close() }
        let root = try await draw(instance)
        let item = try XCTUnwrap(first("item", in: root) { $0.text == "Review requested" })
        let handler = try XCTUnwrap(item.actions?.first { $0.label == "Dismiss" }?.action)
        do {
            _ = try await instance.click(handler: handler)
            XCTFail("the click must fail without write:alerts")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not approved"), "\(error)")
        }
        XCTAssertEqual(world.alertIDs.count, 3)
    }
}
