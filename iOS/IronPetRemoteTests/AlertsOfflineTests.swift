import IronPetKit
import XCTest
@testable import IronPetRemote

/// #940: the Alerts screen lists the alerts the phone synced from its Mac, with the Mac reachable or not. Dismissing writes to the phone's
/// database, and Ask Ghost needs the Mac and says so when it does not answer.
@MainActor
final class AlertsOfflineTests: XCTestCase {
    private var directory: URL!
    private var server: MockIronPetServer!
    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("alerts-offline-\(UUID().uuidString)")
        server = MockIronPetServer()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func json(_ text: String?) -> String {
        text.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    /// The changes a Mac logs for one alert.
    private func changes(_ id: String, title: String, mood: String = "failed", canAsk: Bool = true, node: String? = nil) -> [Change] {
        let node = node ?? mac
        let fields: [(String, String)] = [
            ("title", json(title)), ("subtitle", json("main")), ("label", json("CI failed")), ("symbol", json("xmark.octagon")), ("mood", json(mood)),
            ("date", "1800000000"), ("can_ask", canAsk ? "1" : "0"), ("url", json("https://example.com/\(id)")),
        ]
        return fields.map { field, value in
            sequence += 1
            return Change(id: Change.id(node: node, sequence: sequence), recordType: "alert", recordID: "\(node)/\(id)", field: field, op: .set,
                          value: value, version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: node), nodeID: node, agentID: nil)
        }
    }

    /// A phone that synced two alerts from its Mac and one from another Mac.
    private func syncedPhone() throws -> StandaloneAgentModel {
        let name = "alerts-offline-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try agent.database.apply(changes("al-ci", title: "Build 42") + changes("al-pr", title: "Review waits", mood: "needsInput", canAsk: false)
                                 + changes("al-other", title: "Elsewhere", node: "node_00000000000000bb"))
        return agent
    }

    /// Nothing listens on port 9, so every request fails to connect, as when the Mac is off.
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    private func model(_ agent: StandaloneAgentModel, node: String?, actions: IronPetClient?) -> AlertsModel {
        let model = AlertsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        model.local = PhoneAlerts(database: agent.database, queue: PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "test"), node: { node })
        model.localOnly = true
        model.actions = actions
        return model
    }

    // MARK: S1

    /// S1: with the Mac unreachable, the screen lists the synced alerts and asks the Mac for nothing. They are still there after a relaunch.
    func testTheScreenListsTheSyncedAlertsWhileTheMacIsUnreachable() async throws {
        let agent = try syncedPhone()
        let model = model(agent, node: mac, actions: unreachable)
        await model.reload()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(Set(model.alerts.map(\.id)), ["al-ci", "al-pr"])
        XCTAssertEqual(model.alerts.first { $0.id == "al-ci" }?.title, "Build 42")
        XCTAssertNil(model.lastError, "the list never asked the Mac")

        let relaunched = StandaloneAgentModel(settings: StandaloneSettings(defaults: UserDefaults(suiteName: "alerts-offline-\(UUID().uuidString)")!), directory: directory)
        let again = self.model(relaunched, node: mac, actions: unreachable)
        await again.reload()
        XCTAssertEqual(Set(again.alerts.map(\.id)), ["al-ci", "al-pr"])
    }

    /// S1: the strip and the time under the list come from the phone's `NetworkHealth`, which the sync fills from `sync_peers`. With the Mac
    /// unreachable the strip shows and the time is that of the last stored sync, while the list reads the database.
    func testTheStripAndTheLastSyncTimeShowWhileTheListReadsLocalData() async throws {
        let stored = Date().addingTimeInterval(-3600)
        let health = NetworkHealth(stripDelay: .milliseconds(20))
        health.reportSync(lastSuccess: stored, reachable: false)
        for _ in 0..<200 where !health.stripVisible { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(health.stripVisible, "the strip shows after its delay")
        XCTAssertNotNil(health.failingSince, "the Mac is unreachable")
        XCTAssertEqual(health.lastSync.map { Int($0.timeIntervalSince1970) }, Int(stored.timeIntervalSince1970))
        XCTAssertEqual(health.updatedText(), "Updated 1 h ago")

        let model = model(try syncedPhone(), node: mac, actions: unreachable)
        await model.reload()
        XCTAssertEqual(Set(model.alerts.map(\.id)), ["al-ci", "al-pr"], "the list does not wait for the strip")
    }

    /// A phone that never synced alerts from this Mac shows none, and never those of another Mac.
    func testAnAlertOfAnotherMacNeverShows() async throws {
        let agent = try syncedPhone()
        let neverSynced = model(agent, node: "node_00000000000000cc", actions: nil)
        await neverSynced.reload()
        XCTAssertTrue(neverSynced.alerts.isEmpty)
        XCTAssertTrue(neverSynced.loaded, "the empty state, not an error")
        let noNode = model(agent, node: nil, actions: nil)
        await noNode.reload()
        XCTAssertTrue(noNode.alerts.isEmpty)
    }

    // MARK: S2

    /// S2: dismissing needs no answer from the Mac. The alert goes at once, and a dismiss waits in the queue for the next run.
    func testDismissWorksWithTheMacUnreachable() async throws {
        let agent = try syncedPhone()
        let model = model(agent, node: mac, actions: unreachable)
        await model.reload()
        await model.dismiss(try XCTUnwrap(model.alerts.first { $0.id == "al-ci" }))
        XCTAssertEqual(model.alerts.map(\.id), ["al-pr"])
        XCTAssertNil(model.lastError)
        XCTAssertTrue(try agent.database.changes().filter { $0.op == .delete }.isEmpty, "the phone writes nothing into the change log")
        let queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "test")
        XCTAssertEqual(queue.pending.map(\.kind), [.dismissAlert])
        XCTAssertEqual(queue.pending.map(\.target), ["al-ci"])

        await model.dismissAll()
        XCTAssertTrue(model.alerts.isEmpty)
        XCTAssertTrue(model.loaded)
        let other = self.model(agent, node: "node_00000000000000bb", actions: nil)
        await other.reload()
        XCTAssertEqual(other.alerts.map(\.id), ["al-other"], "the other Mac's alert is not touched")
    }

    // MARK: S3

    /// S3: an alert the Mac adds shows after the next sync, and the screen reads it again when the sync's revision changes.
    func testAnAlertTheMacAddsShowsAfterTheSync() async throws {
        let agent = try syncedPhone()
        let model = model(agent, node: mac, actions: nil)
        await model.reload()
        XCTAssertEqual(model.alerts.count, 2)
        try agent.database.apply(changes("al-new", title: "Deploy failed"))
        await model.reload()
        XCTAssertEqual(Set(model.alerts.map(\.id)), ["al-ci", "al-pr", "al-new"])
    }

    // MARK: S5

    /// S5: Ask Ghost needs the Mac. Unreachable, or with no Mac paired, the notice says so.
    func testAskNeedsTheMac() async throws {
        let model = model(try syncedPhone(), node: mac, actions: unreachable)
        await model.reload()
        await model.ask(try XCTUnwrap(model.alerts.first))
        XCTAssertEqual(model.notice, AlertsModel.needsMac)

        let alone = self.model(try syncedPhone(), node: mac, actions: nil)
        await alone.reload()
        await alone.ask(try XCTUnwrap(alone.alerts.first))
        XCTAssertEqual(alone.notice, AlertsModel.needsMac, "no Mac paired")
    }

    /// S5: with the Mac reachable, Ask Ghost goes to it.
    func testAskGoesToTheMacWhenItAnswers() async throws {
        try server.start()
        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let model = model(try syncedPhone(), node: mac, actions: live)
        model.petName = { "Mochi" }
        await model.reload()
        await model.ask(try XCTUnwrap(model.alerts.first { $0.id == "al-ci" }))
        XCTAssertEqual(server.count("POST /v1/alerts/al-ci/ask"), 1)
        XCTAssertEqual(model.notice, "Sent to Mochi. The answer is in the chat on your Mac.")
    }
}
