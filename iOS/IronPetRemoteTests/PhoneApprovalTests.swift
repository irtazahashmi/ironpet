import XCTest
@testable import IronPetRemote
@testable import IronPetKit

/// The phone agent's approval mode and its Always-allow list (issue 868).
@MainActor
final class PhoneApprovalTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "phone-approval-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    private func center(_ policy: PhoneApprovalPolicy? = nil) -> ComposioApprovalCenter {
        ComposioApprovalCenter(policy: policy ?? PhoneApprovalPolicy(defaults: defaults))
    }

    private func send(_ center: ComposioApprovalCenter, slugs: [String] = ["GMAIL_SEND_EMAIL"]) -> Task<Bool, Never> {
        Task { await center.approve(title: "Run \(slugs.joined(separator: ", "))?", detail: "", slugs: slugs) }
    }

    private func waitForCard(_ center: ComposioApprovalCenter) async {
        for _ in 0..<200 where center.pending == nil { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// S1
    func testANewInstallAsksAndHasNothingAllowed() {
        let policy = PhoneApprovalPolicy(defaults: defaults)
        XCTAssertEqual(policy.mode, .ask)
        XCTAssertEqual(policy.mode.title, "Ask before sending")
        XCTAssertTrue(policy.allowed.isEmpty)
    }

    /// S2
    func testAskModeShowsTheCardForASend() async {
        let center = center()
        let result = send(center)
        await waitForCard(center)
        XCTAssertNotNil(center.pending, "the card shows as before")
        center.answer(true)
        let allowed = await result.value
        XCTAssertTrue(allowed)
    }

    /// S3
    func testDontAskRunsAComposioActionWithoutACard() async {
        let policy = PhoneApprovalPolicy(defaults: defaults)
        policy.mode = .dontAsk
        let center = center(policy)
        let allowed = await send(center, slugs: ["GMAIL_SEND_EMAIL", "SLACK_DELETE_MESSAGE"]).value
        XCTAssertTrue(allowed)
        XCTAssertNil(center.pending)
    }

    /// S4
    func testDontAskStillAsksForAMacToolThatIsNotAllowed() async {
        let policy = PhoneApprovalPolicy(defaults: defaults)
        policy.mode = .dontAsk
        let center = center(policy)
        let result = Task { await center.approve(title: "Run shell?", detail: "ls", runsOn: "Studio", tool: "shell_run") }
        await waitForCard(center)
        XCTAssertEqual(center.pending?.runsOn, "Studio")
        center.answer(false)
        let allowed = await result.value
        XCTAssertFalse(allowed)
    }

    /// S5
    func testAlwaysAllowRemembersThatToolOnly() async {
        let center = center()
        let first = send(center)
        await waitForCard(center)
        XCTAssertEqual(center.pending?.always, [PhoneAllowedTool(kind: .composio, name: "GMAIL_SEND_EMAIL")])
        center.answer(true, always: true)
        _ = await first.value
        let again = await send(center).value
        XCTAssertTrue(again)
        XCTAssertNil(center.pending, "the same action runs without a card")
        let other = send(center, slugs: ["SLACK_SEND_MESSAGE"])
        await waitForCard(center)
        XCTAssertNotNil(center.pending, "a different action still asks")
        center.answer(false)
        _ = await other.value
    }

    func testAlwaysAllowOnAMacToolKeysOnItsName() async {
        let center = center()
        let first = Task { await center.approve(title: "t", detail: "", runsOn: "Studio", tool: "shell_run") }
        await waitForCard(center)
        center.answer(true, always: true)
        _ = await first.value
        let again = await center.approve(title: "t", detail: "", runsOn: "Studio", tool: "shell_run")
        XCTAssertTrue(again)
        let slug = send(center, slugs: ["shell_run"])
        await waitForCard(center)
        XCTAssertNotNil(center.pending, "a Mac tool never allows an action slug of the same name")
        center.answer(false)
        _ = await slug.value
    }

    func testACardWithSeveralSlugsRemembersEachAndNeedsEveryOne() async {
        let center = center()
        let first = send(center, slugs: ["A_SEND", "B_SEND"])
        await waitForCard(center)
        center.answer(true, always: true)
        _ = await first.value
        let both = await send(center, slugs: ["B_SEND", "A_SEND"]).value
        XCTAssertTrue(both)
        let mixed = send(center, slugs: ["A_SEND", "C_SEND"])
        await waitForCard(center)
        XCTAssertNotNil(center.pending, "one slug that is not allowed asks for the whole call")
        center.answer(false)
        _ = await mixed.value
    }

    func testDenyWithAlwaysRemembersNothing() async {
        let center = center()
        let result = send(center)
        await waitForCard(center)
        center.answer(false, always: true)
        _ = await result.value
        XCTAssertTrue(center.policy.allowed.isEmpty)
    }

    /// S6
    func testRemovingAToolFromTheListMakesTheNextCallAsk() async {
        let policy = PhoneApprovalPolicy(defaults: defaults)
        let tool = PhoneAllowedTool(kind: .composio, name: "GMAIL_SEND_EMAIL")
        policy.allow([tool])
        let center = center(policy)
        let allowed = await send(center).value
        XCTAssertTrue(allowed)
        policy.remove(tool)
        let result = send(center)
        await waitForCard(center)
        XCTAssertNotNil(center.pending)
        center.answer(false)
        _ = await result.value
    }

    /// S7
    func testVoiceAndTheChatShareOnePolicyAndApprover() async throws {
        let name = "approval-agent-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), composio: PhoneComposioModel(store: MemoryApprovalComposioStore(), transport: { _ in throw URLError(.notConnectedToInternet) }),
                                         settings: StandaloneSettings(defaults: suite), directory: directory)
        agent.composio.saveAPIKey("ck_test")
        agent.approvalPolicy.mode = .dontAsk
        XCTAssertTrue(agent.approvals.policy === agent.approvalPolicy)
        // `makeTools` is the one place the chat, voice mode and the Action button build their tools.
        let run = try XCTUnwrap(agent.makeTools().first { $0.name == "apps_call" })
        do {
            _ = try await run.run(["tool": "composio/GMAIL_SEND_EMAIL", "arguments": [String: Any]()])
        } catch {
            XCTAssertFalse((error as? AgentError)?.message.contains("declined") ?? false, "no card was asked; the call failed on the network")
        }
        XCTAssertNil(agent.approvals.pending)
    }

    /// S4: an action the user told the phone to remember runs through apps_call without a card.
    func testARememberedActionRunsThroughAppsCallWithoutACard() async throws {
        let policy = PhoneApprovalPolicy(defaults: defaults)
        policy.allow([PhoneAllowedTool(kind: .composio, name: "GMAIL_SEND_EMAIL")])
        let center = center(policy)
        struct Calls: ComposioCalling {
            func call(_ tool: String, _ arguments: [String: Any]) async throws -> String { tool == "COMPOSIO_MULTI_EXECUTE_TOOL" ? "sent" : #"{"data":{"tool_schemas":{}}}"# }
        }
        let call = try XCTUnwrap(ComposioTools.all(Calls(), approver: center).first { $0.name == "apps_call" })
        let answer = try await call.run(["tool": "composio/GMAIL_SEND_EMAIL", "arguments": [String: Any]()])
        XCTAssertEqual(answer, "sent")
        XCTAssertNil(center.pending)
    }

    /// The app tools exist only while Composio is signed in, and the chat labels them by their new names.
    func testTheAppToolsExistOnlyWhileSignedInAndHaveLabels() throws {
        let name = "approval-tools-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), composio: PhoneComposioModel(store: MemoryApprovalComposioStore(), transport: { _ in throw URLError(.notConnectedToInternet) }),
                                         settings: StandaloneSettings(defaults: suite), directory: directory)
        let appTools: Set<String> = ["apps_search", "apps_describe", "apps_call"]
        XCTAssertTrue(Set(agent.makeTools().map(\.name)).isDisjoint(with: appTools.union(["composio_search", "composio_run"])))
        agent.composio.saveAPIKey("ck_test")
        let names = agent.makeTools().map(\.name)
        XCTAssertTrue(appTools.isSubset(of: Set(names)))
        XCTAssertFalse(names.contains("composio_search") || names.contains("composio_run"))
        XCTAssertEqual(PhoneChatMessage.toolLabel("apps_search"), "Looking for an app action")
        XCTAssertEqual(PhoneChatMessage.toolLabel("apps_describe"), "Reading an app action")
        XCTAssertEqual(PhoneChatMessage.toolLabel("apps_call"), "Using your apps")
        XCTAssertEqual(PhoneChatMessage.toolLabel("composio_run"), "Working", "the old name has no label")
    }

    /// S8
    func testAFreshStoreReadsBackTheModeAndTheList() {
        let first = PhoneApprovalPolicy(defaults: defaults)
        first.mode = .dontAsk
        first.allow([PhoneAllowedTool(kind: .composio, name: "GMAIL_SEND_EMAIL"), PhoneAllowedTool(kind: .mac, name: "shell_run")])
        let second = PhoneApprovalPolicy(defaults: defaults)
        XCTAssertEqual(second.mode, .dontAsk)
        XCTAssertEqual(second.allowed, first.allowed)
    }
}

private final class MemoryApprovalComposioStore: ComposioCredentialStoring, @unchecked Sendable {
    private var credential: ComposioCredential?
    func load() -> ComposioCredential? { credential }
    func save(_ credential: ComposioCredential) -> Bool { self.credential = credential; return true }
    func delete() { credential = nil }
}
