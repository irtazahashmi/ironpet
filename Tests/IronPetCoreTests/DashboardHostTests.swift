import XCTest
import IronPetKit
@testable import IronPetCore

/// #936: a dashboard has one host, the Mac that runs its script, timers and storage. Every other Mac shows what the host renders
/// and sends it taps, answers, approvals and agent writes.
@MainActor
final class DashboardHostTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private let script = """
        export default { view(ctx) { return Column([Text("hello"), Button({ label: "Go", onClick: () => ironpet.setData({ ran: true }) })]); } };
        """
    private let classScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.n = 0; }
          render(ctx) { return Column([Text("n=" + this.n), Button({ label: "Go", onClick: (cx) => { this.n += 1; cx.notify(); } })]); }
        }
        """

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }
    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func changes(_ database: Database) throws -> [Change] {
        BackgroundIO.waitForAll()
        return try database.read { try SyncLog.changes($0) }
    }
    private func use(_ database: Database) { SyncFiles.shared = SyncFiles(database: database) }
    private func paths(_ name: String) -> DashboardPaths { DashboardPaths(root: dir.appendingPathComponent("\(name)/dashboards")) }

    /// Applies every change `from` holds to `to`, as a push does: the merge in one write, then the files.
    private func apply(_ from: Database, to: Database, dashboards: DashboardStore) async throws {
        use(to)
        let batch = try changes(from)
        try to.write { try SyncLog.apply($0, batch) }
        await dashboards.applySynced()
    }

    /// What a viewer's calls reach, recorded.
    private final class FakeHost: DashboardHostClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
        var fails = false
        static let pending = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", showsCount: true, count: 7, approval: "pending",
                                             pendingTokens: ["run:gh pr list"], decided: false)
        var view = RemoteDashboardView(dashboard: FakeHost.pending, root: DashboardNode(type: "text", text: "from the host"))
        var summary = FakeHost.pending
        private func record(_ call: String) throws {
            lock.lock(); _calls.append(call); lock.unlock()
            if fails { throw ClientError.transport("offline") }
        }
        func dashboards() async throws -> [RemoteDashboard] { try record("list"); return [summary] }
        func dashboardView(id: String) async throws -> RemoteDashboardView { try record("view \(id)"); return view }
        func dashboardClick(id: String, handler: String, value: String?, secret: String?) async throws -> RemoteDashboardClick {
            try record("click \(id) \(handler) \(value ?? "-")" + (secret == nil ? "" : " secret=\(secret!)")); return RemoteDashboardClick()
        }
        func dashboardBack(id: String) async throws -> RemoteDashboardClick { try record("back \(id)"); return RemoteDashboardClick() }
        func dashboardAnswer(id: String, confirm: String, yes: Bool) async throws -> Bool { try record("answer \(id) \(confirm) \(yes)"); return true }
        func closeDashboard(id: String) async throws { try record("close \(id)") }
        func approveDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard {
            try record("approve \(id) \(tokens.joined(separator: ","))")
            var done = summary; done.approval = "approved"; done.pendingTokens = []; done.decided = true; return done
        }
        func denyDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard { try record("deny \(id)"); return summary }
        func postDashboard(id: String, data: [String: Any]) async throws { try record("post \(id) \(data.keys.sorted().joined(separator: ","))") }
    }

    private let hostNode = "node_00000000000000aa"
    private let thisNode = "node_00000000000000bb"

    /// A Mac `thisNode` that views a dashboard hosted on `hostNode`, the host reachable through `fake` unless `reachable` is false.
    private func viewer(_ fake: FakeHost, reachable: Bool = true, script: String? = nil) throws -> (api: DashboardsAPI, store: DashboardStore) {
        let store = DashboardStore(paths: paths("viewer"), watch: false)
        store.node = thisNode
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", icon: "chart.bar", count: true, capabilities: DashboardCapabilities(run: ["gh pr list"]),
                                                                 host: hostNode), script: script ?? self.script)
        let api = DashboardsAPI(store: store)
        api.host = DashboardRuntime.Host()
        api.hosting = DashboardHosting(node: { self.thisNode }, name: { _ in "Mac A" }, client: { _ in reachable ? fake : nil })
        return (api, store)
    }

    // MARK: S1 and S7

    func testANewDashboardIsHostedOnTheMacThatSavesItAndAnotherMacReceivesTheHost() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        let theirs = DashboardStore(paths: paths("other"), watch: false)
        theirs.node = try node(other)
        try theirs.create(id: "work", manifest: DashboardManifest(title: "Work"), script: "render()")
        XCTAssertEqual(theirs.dashboard("work")?.manifest.host, try node(other))
        let otherNode = try node(other)
        XCTAssertTrue(try changes(other).contains { $0.recordType == SyncLog.dashboard && $0.field == "host" && $0.value == "\"\(otherNode)\"" },
                      "the host is a field of the logged record")

        use(mac)
        let store = DashboardStore(paths: paths("mac"), watch: false)
        try await apply(other, to: mac, dashboards: store)
        XCTAssertEqual(store.dashboard("work")?.manifest.host, try node(other), "the Mac that received it knows who runs it")
        XCTAssertFalse(store.dashboard("work")?.manifest.runs(on: try node(mac)) ?? true)
        XCTAssertTrue(store.runningHere.isEmpty)
        XCTAssertEqual(theirs.runningHere.map(\.id), ["work"])
    }

    func testADashboardWithoutAHostGoesToTheMacThatLoggedItsLastView() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        // A folder written before hosts: no host in the manifest.
        let old = paths("other")
        try FileManager.default.createDirectory(at: old.folder("work"), withIntermediateDirectories: true)
        try Data(#"{"title":"Work","icon":"star","color":"blue"}"#.utf8).write(to: old.manifest("work"))
        try Data("render()".utf8).write(to: old.script("work"))
        let theirs = DashboardStore(paths: old, watch: false)
        XCTAssertEqual(theirs.dashboard("work")?.manifest.host, try node(other), "the Mac that logged it first, with no view yet, is the host")

        // Another Mac that rendered it last takes precedence when it has no host either.
        let third = try fresh()
        use(third)
        let seen = DashboardStore(paths: paths("third"), watch: false)
        let batch = try changes(other).filter { $0.field != "host" }
        try third.write { try SyncLog.apply($0, batch) }
        await seen.applySynced()
        XCTAssertEqual(seen.dashboard("work")?.manifest.host, try node(other))
        _ = mac
    }

    func testMigrationPrefersTheMacThatRenderedLastThenTheFirstWriterThenThisMac() async throws {
        let writer = try fresh(), renderer = try fresh(), mine = try fresh()
        use(writer)
        let theirs = DashboardStore(paths: paths("writer"), watch: false)
        try theirs.create(id: "work", manifest: DashboardManifest(title: "Work"), script: "render()")
        use(renderer)
        XCTAssertTrue(SyncFiles.shared?.dashboardView("work", root: nil) ?? true)
        // The renderer logs a view after it received the record.
        let fromWriter = try changes(writer).filter { $0.field != "host" }
        try renderer.write { try SyncLog.apply($0, fromWriter) }
        XCTAssertTrue(SyncFiles.shared?.dashboardView("work", root: DashboardNode(type: "text", text: "x")) ?? false)

        use(mine)
        let store = DashboardStore(paths: paths("mine"), watch: false)
        let batch = try changes(writer).filter { $0.field != "host" } + changes(renderer).filter { $0.field == "view" || $0.field == "viewed_at" }
        try mine.write { try SyncLog.apply($0, batch) }
        await store.applySynced()
        XCTAssertEqual(store.dashboard("work")?.manifest.host, try node(renderer), "the Mac that logged the last view")
        XCTAssertTrue(try changes(mine).contains { $0.field == "host" && $0.nodeID == (try? node(mine)) }, "the choice is logged")

        // A dashboard only this Mac knows is this Mac's.
        let alone = try fresh()
        use(alone)
        let own = DashboardStore(paths: paths("alone"), watch: false)
        let folder = paths("alone")
        try FileManager.default.createDirectory(at: folder.folder("solo"), withIntermediateDirectories: true)
        try Data(#"{"title":"Solo","icon":"star","color":"blue"}"#.utf8).write(to: folder.manifest("solo"))
        try Data("render()".utf8).write(to: folder.script("solo"))
        own.reload(force: true)
        own.assignHosts()
        XCTAssertEqual(own.dashboard("solo")?.manifest.host, try node(alone))
    }

    // MARK: S2 and S3

    func testAViewerRelaysAPasswordAsSecretAndRunsNothingItself() async throws {
        let fake = FakeHost()
        let (api, _) = try viewer(fake)
        _ = try await api.click(DashboardClickRequest(id: "work", handler: "h0", secret: "pw"))
        XCTAssertEqual(fake.calls, ["click work h0 - secret=pw"])
        XCTAssertEqual(api.secrets.count, 0, "the viewer keeps no text")
    }

    func testAViewerNeverRunsTheScriptAndSendsEveryCallToTheHost() async throws {
        let fake = FakeHost()
        let (api, store) = try viewer(fake)
        var ran = 0
        api.host = DashboardRuntime.Host(change: { _, _, _ in ran += 1; return true })

        let view = try await api.view("work")
        XCTAssertEqual(view.root?.text, "from the host")
        XCTAssertNil(view.notice)
        XCTAssertEqual(view.dashboard.host, hostNode)
        XCTAssertEqual(view.dashboard.hostName, "Mac A")

        _ = try await api.click(DashboardClickRequest(id: "work", handler: "h0", value: "x"))
        _ = try await api.back("work")
        XCTAssertTrue(api.answer(DashboardAnswerRequest(id: "work", confirm: "c1", yes: true)))
        await api.refreshCounts()
        api.close("work")
        try await api.postHosted(DashboardPostRequest(id: "work", data: #"{"open":3}"#), agent: .default)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(Set(fake.calls), ["view work", "click work h0 x", "back work", "answer work c1 true", "list", "close work", "post work open"])
        XCTAssertEqual(api.openInstances, 0, "no instance ran here")
        XCTAssertEqual(ran, 0)
        XCTAssertNil(try? Data(contentsOf: store.paths.storage("work")), "storage.json was not written here")
        XCTAssertEqual(api.list().first?.count, 7, "the count is the host's")
        XCTAssertThrowsError(try api.post(DashboardPostRequest(id: "work", data: #"{"a":1}"#)), "the synchronous post never writes a copy")
    }

    func testTheHostRunsTheHandlerLogsTheViewAndAClassDashboardsViewToo() async throws {
        let database = try fresh()
        use(database)
        let store = DashboardStore(paths: paths("host"), watch: false)
        store.node = hostNode
        try store.create(id: "obj", manifest: DashboardManifest(title: "Obj"), script: script)
        try store.create(id: "cls", manifest: DashboardManifest(title: "Cls"), script: classScript)
        // A view is logged only for a dashboard the log already holds, so the creates are written first.
        store.flush()
        let api = DashboardsAPI(store: store)
        api.hosting = DashboardHosting(node: { self.hostNode })
        XCTAssertEqual(store.dashboard("obj")?.manifest.host, hostNode)

        _ = try await api.view("obj")
        _ = try await api.view("cls")
        defer { api.close("cls") }
        SyncFiles.shared?.waitForDashboardViews()
        let logged = try changes(database).filter { $0.field == "view" }.map(\.recordID)
        XCTAssertEqual(Set(logged), ["obj", "cls"], "S8: a class dashboard's view is logged like an object dashboard's")

        let click = try await api.click(DashboardClickRequest(id: "obj", handler: "h0"))
        XCTAssertNil(click.error)
        XCTAssertEqual(store.data("obj")["ran"] as? Bool, true, "the host wrote its own storage")
    }

    // MARK: S4

    func testAViewerShowsTheSavedViewReadOnlyWhenTheHostCannotBeReached() async throws {
        let database = try fresh()
        use(database)
        let fake = FakeHost()
        fake.fails = true
        let (api, _) = try viewer(fake)
        api.store.flush()
        XCTAssertTrue(SyncFiles.shared?.dashboardView("work", root: DashboardNode(type: "text", text: "last view")) ?? false)

        let view = try await api.view("work")
        XCTAssertEqual(view.root?.text, "last view")
        XCTAssertEqual(view.notice, "Runs on Mac A, not reachable")
        let down = DashboardsAPI(store: api.store)
        down.hosting = DashboardHosting(node: { self.thisNode }, name: { _ in "Mac A" }, client: { _ in nil })
        let offline = try await down.view("work")
        XCTAssertEqual(offline.notice, "Runs on Mac A, not reachable")
        XCTAssertEqual(offline.root?.text, "last view")

        let tap = try await down.click(DashboardClickRequest(id: "work", handler: "h0"))
        XCTAssertEqual(tap.error, "Runs on Mac A, not reachable")
        XCTAssertTrue(tap.effects.isEmpty)
        XCTAssertFalse(down.answer(DashboardAnswerRequest(id: "work", confirm: "c", yes: true)))
        do {
            try await down.postHosted(DashboardPostRequest(id: "work", data: #"{"a":1}"#))
            XCTFail("an agent write is refused, not queued")
        } catch let error as APIError {
            XCTAssertEqual(error.message, "Runs on Mac A, not reachable")
        }
        XCTAssertNil(try? Data(contentsOf: api.store.paths.storage("work")), "nothing was queued or written")
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("click") }, [])
    }

    func testAPhonesRequestToAMacThatDoesNotRunItIsNotPassedOn() async throws {
        let fake = FakeHost()
        let (api, _) = try viewer(fake)
        let view = try await api.view("work", session: DashboardsAPI.remoteSession, relay: false)
        XCTAssertEqual(view.notice, "Runs on Mac A, not reachable")
        let tap = try await api.click(DashboardClickRequest(id: "work", handler: "h0"), session: DashboardsAPI.remoteSession, relay: false)
        XCTAssertNotNil(tap.error)
        XCTAssertEqual(fake.calls, [], "no relaying through another Mac")
    }

    // S9
    func testARenameOnAViewerReachesTheHostWithIdDataAndApprovalsUnchanged() async throws {
        let hostDB = try fresh(), viewerDB = try fresh()
        use(hostDB)
        let hostStore = DashboardStore(paths: paths("rename-host"), watch: false)
        hostStore.node = try node(hostDB)
        let hostAPI = DashboardsAPI(store: hostStore, sources: .init())
        try hostAPI.create(CreateDashboardRequest(id: "work", title: "Work", capabilities: .init(prompt: true), script: script))
        try hostAPI.approve("work")
        try hostAPI.post(id: "work", patch: ["n": 1])

        use(viewerDB)
        let viewerStore = DashboardStore(paths: paths("rename-viewer"), watch: false)
        viewerStore.node = try node(viewerDB)
        try await apply(hostDB, to: viewerDB, dashboards: viewerStore)
        XCTAssertEqual(viewerStore.dashboard("work")?.manifest.title, "Work")
        let viewerAPI = DashboardsAPI(store: viewerStore, sources: .init())
        try viewerAPI.setAppearance(id: "work", title: "Projects", agent: .default)
        XCTAssertTrue(try changes(viewerDB).contains { $0.recordType == SyncLog.dashboard && $0.field == "title" && $0.value == "\"Projects\"" })

        try await apply(viewerDB, to: hostDB, dashboards: hostStore)
        XCTAssertEqual(hostAPI.list().map(\.title), ["Projects"])
        XCTAssertEqual(hostStore.dashboard("work")?.manifest.host, try node(hostDB))
        XCTAssertEqual(hostStore.undecided("work"), [])
        XCTAssertEqual(hostStore.data("work")["n"] as? Int, 1)
    }

    // MARK: S6

    func testChangingTheHostMovesTheScriptWithoutCopyingData() async throws {
        let fake = FakeHost()
        let (api, store) = try viewer(fake)
        let devices = hostDevices()
        api.hosting.devices = { devices }
        XCTAssertFalse(api.runsHere("work"))
        try api.setHost("work", thisNode)
        XCTAssertEqual(store.dashboard("work")?.manifest.host, thisNode)
        XCTAssertTrue(api.runsHere("work"))
        XCTAssertTrue(store.dashboard("work")?.manifest.runs(on: thisNode) ?? false)
        XCTAssertFalse(store.dashboard("work")?.manifest.runs(on: hostNode) ?? true, "the old host stops")
        XCTAssertNil(try? Data(contentsOf: store.paths.storage("work")), "no data was copied")

        XCTAssertThrowsError(try api.setHost("work", "node_00000000000000ff"), "a Mac that is not paired cannot host")
        XCTAssertThrowsError(try api.setHost("work", "mac"), "a host is a node id")
        // An agent names the host when it updates.
        _ = try api.update(UpdateDashboardRequest(id: "work", host: hostNode))
        XCTAssertEqual(store.dashboard("work")?.manifest.host, hostNode)
        XCTAssertTrue(DashboardMCP.tools.contains { ($0["name"] as? String) == "dashboards_update" && "\($0)".contains("host") }, "the tool documents host")
    }

    func testAnInstanceStopsWhenTheHostMovesToAnotherMac() async throws {
        let store = DashboardStore(paths: paths("moving"), watch: false)
        store.node = thisNode
        try store.create(id: "cls", manifest: DashboardManifest(title: "Cls"), script: classScript)
        let api = DashboardsAPI(store: store)
        let devices = hostDevices()
        api.hosting = DashboardHosting(node: { self.thisNode }, name: { _ in "Mac A" }, client: { _ in FakeHost() }, devices: { devices })
        _ = try await api.view("cls")
        XCTAssertEqual(api.openInstances, 1)
        try api.setHost("cls", hostNode)
        XCTAssertEqual(api.openInstances, 0, "the old host stops running it, with its timers")
    }

    private func hostDevices() -> SessionDevices {
        let peer = SyncPeerRecord(nodeID: hostNode, name: "Mac A", kind: .mac, direction: .outbound, deviceID: "dev", endpoint: URL(string: "http://127.0.0.1:1")!,
                                  pin: nil, lastSuccess: Date())
        return SessionDevices(thisNode: thisNode, thisName: "Mac B", devices: [], peers: [peer], tokens: [hostNode], now: Date())
    }

    // MARK: S9

    func testApproveOnAViewerIsSavedOnTheHostOnly() async throws {
        let fake = FakeHost()
        let (api, store) = try viewer(fake)
        _ = try await api.view("work")
        XCTAssertEqual(api.list().first?.pendingTokens, ["run:gh pr list"], "the sheet lists what the host listed")
        XCTAssertThrowsError(try api.approve("work"), "this Mac's approvals.json does not decide")

        try await api.approveHosted("work", tokens: Set(["run:gh pr list"]))
        XCTAssertEqual(fake.calls.last, "approve work run:gh pr list")
        XCTAssertFalse(store.wasDecided("work"), "nothing was saved here")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.approvals.path))
        XCTAssertEqual(api.list().first?.approval, "approved", "the host's answer shows")

        let down = DashboardsAPI(store: store)
        down.hosting = DashboardHosting(node: { self.thisNode }, name: { _ in "Mac A" }, client: { _ in nil })
        do { try await down.denyHosted("work"); XCTFail("refused when the host is away") } catch let error as APIError {
            XCTAssertEqual(error.message, "Runs on Mac A, not reachable")
        }
    }

    // MARK: #1146, an unchanged hosted view

    /// A host client whose view comes from a real class dashboard running in another `DashboardsAPI`.
    private final class BackedHost: DashboardHostClient, @unchecked Sendable {
        let api: DashboardsAPI
        init(api: DashboardsAPI) { self.api = api }
        func dashboards() async throws -> [RemoteDashboard] { await MainActor.run { api.list() } }
        func dashboardView(id: String) async throws -> RemoteDashboardView { try await api.view(id, relay: false) }
        func dashboardClick(id: String, handler: String, value: String?, secret: String?) async throws -> RemoteDashboardClick { RemoteDashboardClick() }
        func dashboardBack(id: String) async throws -> RemoteDashboardClick { RemoteDashboardClick() }
        func dashboardAnswer(id: String, confirm: String, yes: Bool) async throws -> Bool { true }
        func closeDashboard(id: String) async throws {}
        func approveDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard { try await MainActor.run { try api.summary(id) } }
        func denyDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard { try await MainActor.run { try api.summary(id) } }
        func postDashboard(id: String, data: [String: Any]) async throws {}
    }

    func testAHostedClassDashboardThatChangedNothingSendsNothingOnEveryPoll() async throws {
        let hostStore = DashboardStore(paths: paths("host"), watch: false)
        hostStore.node = hostNode
        let hostAPI = DashboardsAPI(store: hostStore)
        hostAPI.host = DashboardRuntime.Host()
        hostAPI.hosting = DashboardHosting(node: { self.hostNode }, name: { _ in "Mac B" }, client: { _ in nil })
        try hostStore.create(id: "work", manifest: DashboardManifest(title: "Work", icon: "chart.bar", host: hostNode), script: classScript)

        let backed = BackedHost(api: hostAPI)
        let (api, _) = try viewer(FakeHost(), script: classScript)
        api.hosting = DashboardHosting(node: { self.thisNode }, name: { _ in "Mac A" }, client: { _ in backed })
        api.watchInterval = .milliseconds(30)
        var changes = 0
        let token = api.changes.observe { changes += 1 }
        var signals = 0
        let signal = api.viewChanges("work").observe { signals += 1 }
        defer { api.close("work"); hostAPI.close("work", relay: false); withExtendedLifetime((token, signal)) {} }

        let first = try await api.view("work")
        XCTAssertEqual(first.root?.children?.first?.text, "n=0")
        changes = 0; signals = 0
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(changes, 0, "several polls of a host that changed nothing send no change")
        XCTAssertEqual(signals, 0)
    }
}
