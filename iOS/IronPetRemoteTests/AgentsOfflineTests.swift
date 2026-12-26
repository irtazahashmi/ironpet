import IronPetKit
import XCTest
@testable import IronPetRemote

/// #939: the Agents tab lists the coding sessions the phone synced from its Mac, with the Mac reachable or not. Mark as seen and Ask Ghost
/// need the Mac, and say so when it does not answer.
@MainActor
final class AgentsOfflineTests: XCTestCase {
    private var directory: URL!
    private var server: MockIronPetServer!
    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("agents-offline-\(UUID().uuidString)")
        server = MockIronPetServer()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func json(_ text: String?) -> String {
        text.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    /// The changes a Mac logs for one session.
    private func changes(_ id: String, status: String, label: String, workspace: String, node: String? = nil, detail: String? = nil) -> [Change] {
        let node = node ?? mac
        let fields: [(String, String)] = [
            ("source", json("claude")), ("source_name", json("Claude Code")), ("status", json(status)), ("status_label", json(label)),
            ("workspace", json(workspace)), ("prompt", json("Fix the login test")), ("detail", json(detail)), ("summary", "null"),
            ("updated", "1800000000"),
        ]
        return fields.map { field, value in
            sequence += 1
            return Change(id: Change.id(node: node, sequence: sequence), recordType: "coding_session", recordID: "\(node)/\(id)", field: field, op: .set,
                          value: value, version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: node), nodeID: node, agentID: nil)
        }
    }

    /// A phone that synced two sessions from its Mac and one from another Mac.
    private func syncedPhone() throws -> StandaloneAgentModel {
        let name = "agents-offline-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let batch = changes("s-needs", status: "needs_input", label: "Needs input", workspace: "demo-app", detail: "Allow npm test?")
            + changes("s-done", status: "done", label: "Done", workspace: "docs")
            + changes("s-other", status: "running", label: "Running", workspace: "elsewhere", node: "node_00000000000000bb")
        try agent.database.apply(batch)
        return agent
    }

    /// Nothing listens on port 9, so every request fails to connect, as when the Mac is off.
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    private func model(_ agent: StandaloneAgentModel, node: String?, actions: IronPetClient?) -> AgentsModel {
        let model = AgentsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        model.local = LocalCodingSessions(database: agent.database, node: { node })
        model.localOnly = true
        model.actions = actions
        return model
    }

    // MARK: S1

    /// S1: with the Mac unreachable, the tab lists the synced sessions and asks the Mac for nothing.
    func testTheTabListsTheSyncedSessionsWhileTheMacIsUnreachable() async throws {
        let model = model(try syncedPhone(), node: mac, actions: unreachable)
        await model.reload()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.needsInput.map(\.id), ["s-needs"])
        XCTAssertEqual(model.finished.map(\.id), ["s-done"])
        XCTAssertNil(model.lastError, "the list never asked the Mac")
        let detail = await model.detail("s-needs")
        XCTAssertEqual(detail?.detail, "Allow npm test?")
    }

    // MARK: S3

    /// S3: a phone that never synced sessions from this Mac shows none, and never those of another Mac.
    func testASessionOfAnotherMacNeverShows() async throws {
        let agent = try syncedPhone()
        let neverSynced = model(agent, node: "node_00000000000000cc", actions: nil)
        await neverSynced.reload()
        XCTAssertTrue(neverSynced.agents.isEmpty)
        XCTAssertTrue(neverSynced.loaded, "the empty state, not an error")
        let noNode = model(agent, node: nil, actions: nil)
        await noNode.reload()
        XCTAssertTrue(noNode.agents.isEmpty)
        let other = model(agent, node: "node_00000000000000bb", actions: nil)
        await other.reload()
        XCTAssertEqual(other.agents.map(\.id), ["s-other"])
    }

    // MARK: S5

    /// S5: Mark as seen and Ask Ghost need the Mac. Unreachable, the session stays and the notice says why.
    func testMarkAsSeenAndAskNeedTheMac() async throws {
        let model = model(try syncedPhone(), node: mac, actions: unreachable)
        await model.reload()
        let done = try XCTUnwrap(model.finished.first)
        let taken = await model.acknowledge(done)
        XCTAssertFalse(taken)
        XCTAssertEqual(model.notice, AgentsModel.needsMac)
        XCTAssertEqual(model.finished.map(\.id), ["s-done"])
        await model.ask(try XCTUnwrap(model.needsInput.first))
        XCTAssertEqual(model.notice, AgentsModel.needsMac)

        let alone = self.model(try syncedPhone(), node: mac, actions: nil)
        await alone.reload()
        await alone.ask(try XCTUnwrap(alone.needsInput.first))
        XCTAssertEqual(alone.notice, AgentsModel.needsMac, "no Mac paired")
    }

    /// S5: with the Mac reachable, Mark as seen goes to it and the session leaves the list at once, before the next sync brings the Mac's list.
    func testMarkAsSeenGoesToTheMacAndHidesTheSession() async throws {
        try server.start()
        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let model = model(try syncedPhone(), node: mac, actions: live)
        model.petName = { "Mochi" }
        await model.reload()
        let taken = await model.acknowledge(try XCTUnwrap(model.finished.first))
        XCTAssertTrue(taken)
        XCTAssertEqual(server.count("POST /v1/agents/s-done/acknowledge"), 1)
        XCTAssertTrue(model.finished.isEmpty)
        await model.ask(try XCTUnwrap(model.needsInput.first))
        XCTAssertEqual(server.count("POST /v1/agents/s-needs/ask"), 1)
        XCTAssertEqual(model.notice, "Sent to Mochi. The answer is in the chat on your Mac.")
    }
}
