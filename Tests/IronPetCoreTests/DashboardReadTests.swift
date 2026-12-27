import XCTest
@testable import IronPetKit
@testable import IronPetCore

@MainActor
final class DashboardReadTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-reads-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class Recorder: @unchecked Sendable {
        var reads: [String] = []
        var searches: [String] = []
    }

    private func host(_ recorder: Recorder) -> DashboardRuntime.Host {
        DashboardRuntime.Host(read: { name in
            recorder.reads.append(name)
            return name == "notifications" ? [["id": "n1", "title": "Build done"]] : [["name": name]]
        }, search: { name, query in
            recorder.searches.append("\(name):\(query)")
            return [["title": "hit for \(query)"]]
        })
    }

    // S1
    func testEachNewReadReturnsWhatTheHostGivesWhenApproved() async throws {
        let recorder = Recorder()
        let script = """
            export default { view() {
              const n = ironpet.notifications();
              return Column([
                Text(n[0].title),
                Text(String(ironpet.journal().length)), Text(String(ironpet.time().length)),
                Text(String(ironpet.automations().length)), Text(String(ironpet.meetings().length)),
                Text(ironpet.memorySearch("  plans ")[0].title), Text(ironpet.screenSearch("invoice")[0].title),
              ]);
            } };
            """
        let allowed: Set<String> = ["read:notifications", "read:journal", "read:time", "read:automations", "read:meetings", "read:memory", "read:screen"]
        let out = try await DashboardRuntime.render(script: script, data: [:], allowed: allowed, host: host(recorder))
        XCTAssertEqual(out.root.children?.compactMap(\.text), ["Build done", "1", "1", "1", "1", "hit for plans", "hit for invoice"])
        XCTAssertEqual(recorder.reads, ["notifications", "journal", "time", "automations", "meetings"])
        XCTAssertEqual(recorder.searches, ["memory:plans", "screen:invoice"])
    }

    // S2
    func testAReadWithoutItsTokenFailsAndReadsNothing() async throws {
        let recorder = Recorder()
        let calls = ["ironpet.journal()", "ironpet.notifications()", "ironpet.time()", "ironpet.automations()", "ironpet.meetings()",
                     "ironpet.memorySearch('x')", "ironpet.screenSearch('x')"]
        for call in calls {
            let script = "export default { view() { \(call); return Column([]); } };"
            do {
                _ = try await DashboardRuntime.render(script: script, data: [:], allowed: ["read:inbox"], host: host(recorder))
                XCTFail("\(call) should be refused")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("not approved"), "\(call): \(error)")
            }
        }
        XCTAssertTrue(recorder.reads.isEmpty)
        XCTAssertTrue(recorder.searches.isEmpty)
    }

    func testASearchNeedsText() async throws {
        let recorder = Recorder()
        let script = "export default { view() { ironpet.memorySearch('  '); return Column([]); } };"
        do {
            _ = try await DashboardRuntime.render(script: script, data: [:], allowed: ["read:memory"], host: host(recorder))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("needs a text"), "\(error)")
        }
        XCTAssertTrue(recorder.searches.isEmpty)
    }

    func testTheManifestAcceptsTheNewReadsAndRefusesOthers() {
        for name in ["notifications", "journal", "time", "memory", "screen", "automations", "meetings"] {
            let manifest = DashboardManifest(title: "T", capabilities: .init(read: [name]))
            XCTAssertNil(DashboardValidator.problem(manifest: manifest, script: ""), name)
        }
        let bad = DashboardManifest(title: "T", capabilities: .init(read: ["passwords"]))
        XCTAssertNotNil(DashboardValidator.problem(manifest: bad, script: ""))
    }

    // S3
    func testAddingAReadToAnApprovedManifestMarksOnlyThatReadAsNew() throws {
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        let api = DashboardsAPI(store: store)
        _ = try api.create(CreateDashboardRequest(id: "board", title: "Board", capabilities: .init(read: ["inbox"], prompt: true), script: "export default { view() { return Column([]); } };"))
        try api.approve("board")
        try api.update(UpdateDashboardRequest(id: "board", capabilities: .init(read: ["inbox", "memory"], prompt: true)))
        XCTAssertEqual(store.undecided("board"), ["read:memory"])
        let summary = try api.summary("board")
        XCTAssertEqual(summary.pendingTokens, ["read:memory"])
        let read = summary.capabilities.first { $0.kind == "read" }
        XCTAssertEqual(read?.isNew, true)
        XCTAssertEqual(summary.capabilities.first { $0.kind == "prompt" }?.isNew, false)
        XCTAssertEqual(read?.detail, "Reads inbox, memory.")
    }

    // S4
    func testAChangedInboxTitleRedrawsAnObjectAndAClassDashboardAndOnlyThose() async throws {
        let title = Box("Reply to Sam")
        let bus = APIEventBus()
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        store.events = bus
        let api = DashboardsAPI(store: store, sources: .init(inbox: { [["id": "1", "title": title.value]] }))
        let object = "export default { view() { return Column(ironpet.inbox().map(i => Text(i.title))); } };"
        let cls = "export default class extends Dashboard { render() { return Column(ironpet.inbox().map(i => Text(i.title))); } }"
        for (id, script, read) in [("object", object, ["inbox"]), ("klass", cls, ["inbox"]), ("other", object, ["alerts"])] {
            _ = try api.create(CreateDashboardRequest(id: id, title: id, capabilities: .init(read: read), script: script))
            try api.approve(id)
        }
        for id in ["object", "klass"] {
            let first = try await api.view(id)
            XCTAssertEqual(first.root?.children?.first?.text, "Reply to Sam", id)
        }
        var seen: [String?] = []
        let subscription = bus.subscribe { if $0.kind == .dashboardsChanged { seen.append($0.id) } }
        var redraws = 0
        let token = api.changes.observe { redraws += 1 }

        title.value = "Reply to Alex"   // the count of items stays 1
        api.sourceChanged("inbox")

        XCTAssertEqual(Set(seen.compactMap { $0 }), ["object", "klass"], "a dashboard that does not read the inbox is left alone")
        XCTAssertGreaterThan(redraws, 0)
        for id in ["object", "klass"] {
            let second = try await api.view(id)
            XCTAssertEqual(second.root?.children?.first?.text, "Reply to Alex", id)
        }
        subscription.cancel()
        withExtendedLifetime(token) {}
        api.close("klass")
    }

    private final class Box: @unchecked Sendable {
        var value: String
        init(_ value: String) { self.value = value }
    }

    // The real wiring: IronPetAPI builds the host closures over its own stores, with no stub.
    private func notificationRig() throws -> ContractRig {
        let rig = try ContractRig()
        _ = rig.notificationStore.add(NotificationDraft(source: "mail", type: .reminder, title: "Build done", summary: "main is green"))
        _ = try rig.api.dashboards.create(CreateDashboardRequest(
            id: "feed", title: "Feed", capabilities: .init(read: ["notifications"]),
            script: "export default { view() { return Column(ironpet.notifications().map(n => Text(n.title + '|' + n.summary + '|' + n.source))); } };"))
        return rig
    }

    // S1, through the real wiring
    func testNotificationsComeFromTheRealStore() async throws {
        let rig = try notificationRig()
        try rig.api.dashboards.approve("feed")
        let view = try await rig.api.dashboards.view("feed")
        XCTAssertEqual(view.error, nil)
        XCTAssertEqual(view.root?.children?.compactMap(\.text), ["Build done|main is green|mail"])
    }

    // S2, through the real wiring
    func testWithoutApprovalTheRealStoreIsNotRead() async throws {
        let rig = try notificationRig()
        let view = try await rig.api.dashboards.view("feed")
        XCTAssertTrue(view.error?.contains("not approved") == true, "\(String(describing: view.error))")
        XCTAssertNil(view.root)
    }

    // S5: the phone's route runs the script on the Mac and gets the data.
    func testThePhoneRouteRendersADashboardThatUsesANewRead() async throws {
        let rig = try notificationRig()
        let remote = RemoteDashboards(api: rig.api)
        try rig.api.dashboards.approve("feed")
        let view = try await remote.view("feed")
        let root = try XCTUnwrap(view["root"] as? [String: Any])
        let texts = (root["children"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
        XCTAssertEqual(texts, ["Build done|main is green|mail"])
        XCTAssertNil(view["error"])
        remote.close("feed")
    }

    // S4 and S5: a change in the real store reaches the dashboards that read it, and the phone's next view shows it.
    func testANewNotificationSignalsOnlyItsReadersAndThePhoneViewShowsIt() async throws {
        let rig = try notificationRig()
        _ = try rig.api.dashboards.create(CreateDashboardRequest(
            id: "quiet", title: "Quiet", capabilities: .init(read: ["alerts"]),
            script: "export default { view() { return Column([Text('quiet')]); } };"))
        try rig.api.dashboards.approve("feed")
        try rig.api.dashboards.approve("quiet")
        let remote = RemoteDashboards(api: rig.api)
        _ = try await remote.view("feed")
        var signalled: [String?] = []
        let subscription = rig.api.events.subscribe { if $0.kind == .dashboardsChanged { signalled.append($0.id) } }
        _ = rig.notificationStore.add(NotificationDraft(source: "mail", type: .reminder, title: "Deploy done", summary: "ok"))
        XCTAssertTrue(signalled.isEmpty, "the signal for a burst comes in a later run loop turn")
        let deadline = Date().addingTimeInterval(5)
        while signalled.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(signalled.compactMap { $0 }, ["feed"])
        subscription.cancel()
        let view = try await remote.view("feed")
        let root = try XCTUnwrap(view["root"] as? [String: Any])
        let texts = (root["children"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        XCTAssertEqual(Set(texts), ["Build done|main is green|mail", "Deploy done|ok|mail"])
        remote.close("feed")
    }
}
