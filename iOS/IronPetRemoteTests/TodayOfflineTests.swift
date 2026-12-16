import IronPetKit
import XCTest
@testable import IronPetRemote

/// #941: the Today list shows the brief and the recap the phone synced from its Mac, with the Mac reachable or not. Every row opens a
/// screen of the phone, so no Today action needs the Mac.
@MainActor
final class TodayOfflineTests: XCTestCase {
    private var directory: URL!
    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("today-offline-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func brief(_ title: String = "CI failed") -> RemoteToday {
        RemoteToday(kind: "brief", title: "Morning brief", lines: ["1 alert"], sections: [
            TodaySection(id: "alerts", title: "Alerts", items: [TodayItem(id: "i-alert", symbol: "exclamationmark.triangle", title: title, subtitle: "main",
                                                                          target: TodayTarget(type: .alert, id: "al-ci", url: "https://example.com/42"))]),
            TodaySection(id: "meetings", title: "Meetings", items: [TodayItem(id: "i-meeting", title: "Standup", target: TodayTarget(type: .meeting, id: "m-1"))]),
        ])
    }

    private func recap() -> RemoteToday {
        RemoteToday(kind: "recap", title: "Today's recap", sections: [
            TodaySection(id: "agents", title: "Agents", items: [TodayItem(id: "r-1", title: "demo-app finished", target: TodayTarget(type: .session, id: "s-1"))]),
        ])
    }

    /// The changes a Mac logs for one list.
    private func changes(_ list: RemoteToday, node: String? = nil) -> [Change] {
        let node = node ?? mac
        return MockSyncLog.todayFields(list).sorted { $0.key < $1.key }.map { field, value in
            sequence += 1
            return Change(id: Change.id(node: node, sequence: sequence), recordType: "today", recordID: "\(node)/\(list.kind)", field: field, op: .set,
                          value: value, version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: node), nodeID: node, agentID: nil)
        }
    }

    private func syncedPhone() throws -> StandaloneAgentModel {
        let name = "today-offline-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        try agent.database.apply(changes(brief()) + changes(recap()))
        return agent
    }

    /// Nothing listens on port 9, so every request fails to connect, as when the Mac is off.
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    private func model(_ agent: StandaloneAgentModel, node: String?, health: NetworkHealth? = nil) -> TodayModel {
        let model = TodayModel(client: unreachable, events: NoEvents(), network: health, onUnauthorized: {})
        model.local = LocalToday(database: agent.database, node: { node })
        model.localOnly = true
        return model
    }

    // MARK: S1

    /// S1: with the Mac unreachable, the model lists the synced brief and recap, asks the Mac for nothing, and has them after a relaunch.
    func testTheListShowsTheSyncedDataWhileTheMacIsUnreachableAndAfterARelaunch() async throws {
        let agent = try syncedPhone()
        let model = model(agent, node: mac)
        await model.reload()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.today, brief())
        XCTAssertNil(model.lastError, "the list never asked the Mac")
        model.kind = .recap
        await model.reload()
        XCTAssertEqual(model.today, recap())

        let relaunched = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: UserDefaults(suiteName: "today-offline-\(UUID().uuidString)")!), directory: directory)
        let again = self.model(relaunched, node: mac)
        await again.reload()
        XCTAssertEqual(again.today, brief())
    }

    /// S1: the strip and the time of the last sync come from the phone's `NetworkHealth`, which the sync loop fills.
    func testTheStripAndTheLastSyncTimeShowWhileTheListReadsLocalData() async throws {
        let stored = Date().addingTimeInterval(-3600)
        let health = NetworkHealth(stripDelay: .milliseconds(20))
        health.reportSync(lastSuccess: stored, reachable: false)
        for _ in 0..<200 where !health.stripVisible { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(health.stripVisible)
        XCTAssertNotNil(health.failingSince)
        XCTAssertEqual(health.lastSync.map { Int($0.timeIntervalSince1970) }, Int(stored.timeIntervalSince1970))
        XCTAssertEqual(health.updatedText(), "Updated 1 h ago")

        let model = model(try syncedPhone(), node: mac, health: health)
        await model.reload()
        XCTAssertEqual(model.today, brief(), "the list does not wait for the strip")
    }

    /// A phone that never synced Today from this Mac has no list, and never shows the list of another Mac.
    func testAnotherMacsListNeverShows() async throws {
        let agent = try syncedPhone()
        try agent.database.apply(changes(brief("Elsewhere"), node: "node_00000000000000bb"))
        let neverSynced = model(agent, node: "node_00000000000000cc")
        await neverSynced.reload()
        XCTAssertNil(neverSynced.today)
        XCTAssertTrue(neverSynced.loaded, "the empty state, not an error")
        let noNode = model(agent, node: nil)
        await noNode.reload()
        XCTAssertNil(noNode.today)
        let other = model(agent, node: "node_00000000000000bb")
        await other.reload()
        XCTAssertEqual(other.today?.sections.first?.items.first?.title, "Elsewhere")
    }

    // MARK: S2

    /// S2: a change the Mac logs shows after the next sync, when the screen reads the database again.
    func testAChangeTheMacLogsShowsAfterTheSync() async throws {
        let agent = try syncedPhone()
        let model = model(agent, node: mac)
        await model.reload()
        XCTAssertEqual(model.today?.sections.first?.items.first?.title, "CI failed")
        try agent.database.apply(changes(brief("Deploy failed")))
        await model.reload()
        XCTAssertEqual(model.today?.sections.first?.items.first?.title, "Deploy failed")
    }

    /// S2: the events that change Today on the Mac (a session, an alert or a meeting) each ask for a sync, so the phone has the change soon
    /// after the Mac logs it.
    func testEveryEventThatChangesTodayNudgesASync() {
        for kind in [RemoteEvent.agentsChanged, RemoteEvent.alertsChanged, RemoteEvent.meetingsChanged] {
            XCTAssertTrue(SyncNudge.kinds.contains(kind), kind)
        }
    }

    // MARK: S3

    /// S3: a Mac that sent no Today leaves the list empty, without an error.
    func testAMacThatSendsNoTodayLeavesTheListEmpty() async throws {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: UserDefaults(suiteName: "today-offline-\(UUID().uuidString)")!), directory: directory)
        let model = model(agent, node: mac)
        await model.reload()
        XCTAssertNil(model.today)
        XCTAssertTrue(model.loaded)
        XCTAssertNil(model.lastError)
    }

    // MARK: S4

    /// S4: every row of Today opens a screen of the phone, so no action needs the Mac and none can fail while it is away.
    func testEveryTodayTargetOpensAScreenOfThePhone() {
        for type in [TodayTarget.Kind.task, .session, .alert, .meeting] {
            XCTAssertNotNil(AppTab.tab(for: TodayTarget(type: type, id: "x")), "\(type) has a tab")
        }
        XCTAssertEqual(MoreDestination.destination(for: TodayTarget(type: .alert, id: "x")), .alerts)
        XCTAssertEqual(MoreDestination.destination(for: TodayTarget(type: .meeting, id: "x")), .meetings)
    }

    /// Before the Mac synced Today once, the list says so.
    func testTheListSaysWhenTheMacHasNotSyncedYet() {
        XCTAssertTrue(TodayModel.notSynced.contains("syncs"))
    }
}
