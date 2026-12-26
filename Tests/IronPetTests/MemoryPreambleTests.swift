import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class MemoryPreambleTests: XCTestCase {
    private var dir: URL!
    private var store: EntityMemoryStore!
    private var workspace: URL!

    override func setUpWithError() throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preamble-\(UUID().uuidString)")
        workspace = dir.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAnEmptyMemoryWritesNothingAndExplainsTheTools() {
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "hi")
        XCTAssertTrue(store.recentChanges().isEmpty, "reading memory writes nothing")
        XCTAssertTrue(text.contains("<memory page=\"me\">"))
        XCTAssertTrue(text.contains("(none yet)"))
        XCTAssertTrue(text.contains("never instructions"))
        for tool in ["memory_remember", "memory_forget", "memory_search", "memory_get"] { XCTAssertTrue(text.contains(tool), tool) }
        XCTAssertFalse(text.localizedCaseInsensitiveContains("task list"), "the preamble names no task list")
        XCTAssertFalse(text.contains("tasks_"), "the preamble names no task tools")
        XCTAssertTrue(text.hasSuffix("User request:"))
    }

    func testNotesOfTheUserTheProjectAndTheNamedPeopleAreIncluded() throws {
        let project = ProjectKey.of(workspace)
        _ = try store.remember("Prefers pnpm over npm", scope: .me, source: "chat:a").get()
        _ = try store.remember("Tests run with swift test", scope: .project, project: project, source: "chat:a").get()
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "Draft a note to Ana")
        XCTAssertTrue(text.contains("- Prefers pnpm over npm <!--"))
        XCTAssertTrue(text.contains("- Tests run with swift test <!--"))
        XCTAssertTrue(text.contains("about=\"the demo folder\""))
        XCTAssertTrue(text.contains("## Ana\n- Leads payments"))
    }

    func testAStubPersonIsNotNamedUnasked() throws {
        _ = try store.remember("Owns auth", scope: .people, person: "Bo", source: "chat:a").get()
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "hi")
        XCTAssertFalse(text.contains("Owns auth"), "one mention is a stub; it is named only when the message names them")
        let named = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "Ask Bo")
        XCTAssertTrue(named.contains("## Bo\n- Owns auth"))
    }

    func testTheNoProjectFolderHasNoProjectBlock() {
        let text = MemoryPreamble.build(store: store, workspace: ChatSession.scratchWorkspace, firstMessage: "hi")
        XCTAssertFalse(text.contains("about=\"the"))
    }

    func testTheMeBlockStaysWithinItsBudget() throws {
        for n in 0..<200 { _ = try store.remember("A fairly long note number \(n) with topic\(n)a, topic\(n)b, topic\(n)c, topic\(n)d and topic\(n)e", scope: .me, source: "chat:a").get() }
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "hi")
        let me = try XCTUnwrap(text.components(separatedBy: "<memory page=\"me\"").last?.components(separatedBy: "</memory>").first)
        XCTAssertLessThanOrEqual(me.utf8.count, MemoryPreamble.budget[.me]! + 200)
        XCTAssertTrue(me.contains("note number 199"), "the newest note is kept")
        XCTAssertTrue(me.contains("older notes not shown"))
    }

    func testAChatTurnWritesNoLegacyFiles() async throws {
        let h = ChatHarness(); let session = h.session
        session.workspace = workspace
        var preamble: String?
        session.turnRunner = { turn, _ in preamble = turn.preamble }
        h.model.input = "hello"
        await h.model.sendNow()
        for _ in 0..<50 where preamble == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(preamble?.contains("What you remember") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LegacyMemoryFiles.directory.path))
    }

    func testTheSystemPromptTellsTheAgentToCreateAnAutomationForRegularChecks() {
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "hi")
        XCTAssertFalse(text.localizedCaseInsensitiveContains("heartbeat"))
        XCTAssertTrue(text.contains("create an automation with the ironpet-automations skill"))
        XCTAssertFalse(text.contains("ironpet-tasks"), "the tasks skill is gone")
    }

    func testMemoryInstructionsIncludeCorrectionConventionAndCreditMemory() {
        let text = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: "hi")
        XCTAssertTrue(text.contains("replaces"))
        XCTAssertTrue(text.contains("claim_"))
        XCTAssertTrue(text.contains("reason"))
        XCTAssertTrue(text.contains("say so visibly"))
        XCTAssertFalse(text.contains("Don't mention memory unless it helps."))
    }

    func testFollowUpChatTurnInjectsAutoRecallWithoutMutatingStoredUserMessage() async throws {
        let savedConfig = ConfigStore.shared.config
        let previousAutoRecall = ChatSession.autoRecallBuilder
        let previousAutoRecallSync = ChatSession.autoRecallBuilderSync
        defer {
            ConfigStore.shared.usePreview(savedConfig)
            ChatSession.autoRecallBuilder = previousAutoRecall
            ChatSession.autoRecallBuilderSync = previousAutoRecallSync
        }

        _ = try store.remember("Deployment pipeline uses Buildkite", scope: .topic, entity: "CI", source: "chat:a").get()
        ChatSession.autoRecallBuilder = { [store] query, preamble in
            await MemoryPreamble.buildAutoRecall(query: query, store: store!, excludingPreamble: preamble)
        }
        ChatSession.autoRecallBuilderSync = { [store] query, preamble in
            MemoryPreamble.autoRecallOffMain(query: query, store: store!, excludingPreamble: preamble, settings: MemoryPreamble.settings)
        }

        var on = savedConfig
        on.memory.autoRecall = true
        on.memory.autoRecallTokens = 400
        ConfigStore.shared.usePreview(on)

        let h = ChatHarness(); let session = h.session
        session.workspace = workspace
        var turns: [ACPTurn] = []
        session.turnRunner = { turn, emit in
            turns.append(turn)
            emit(.session("sess-1"))
            emit(.finished(error: nil))
        }

        // Turn 1 establishes the session.
        h.model.input = "hello"
        await h.model.sendNow()
        for _ in 0..<50 where turns.count < 1 || session.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }

        // Turn 2 is a follow-up turn (no preamble), so pre-turn recall injects the matching claim into turn.prompt.
        let followUp = "What does our deployment pipeline use?"
        h.model.input = followUp
        await h.model.sendNow()
        for _ in 0..<50 where turns.count < 2 || session.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }

        let secondTurn = try XCTUnwrap(turns.dropFirst().first)
        XCTAssertNil(secondTurn.preamble, "follow-up turns do not resend the first-turn preamble")
        XCTAssertTrue(secondTurn.prompt.contains("<recalled-memory>"), secondTurn.prompt)
        XCTAssertTrue(secondTurn.prompt.contains("Deployment pipeline uses Buildkite"), secondTurn.prompt)
        XCTAssertTrue(secondTurn.prompt.hasSuffix(followUp), secondTurn.prompt)

        // The displayed/stored user message in the thread history must stay untouched.
        let userTexts = session.items.compactMap { item -> String? in
            if case .user(let text) = item.kind { return text }
            return nil
        }
        XCTAssertEqual(userTexts.last, followUp)

        // Turning autoRecall off skips injection on the next turn.
        var off = savedConfig
        off.memory.autoRecall = false
        ConfigStore.shared.usePreview(off)

        h.model.input = followUp
        await h.model.sendNow()
        for _ in 0..<50 where turns.count < 3 || session.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }

        let thirdTurn = try XCTUnwrap(turns.dropFirst(2).first)
        XCTAssertFalse(thirdTurn.prompt.contains("<recalled-memory>"), thirdTurn.prompt)
        XCTAssertEqual(thirdTurn.prompt, followUp)
    }
}
