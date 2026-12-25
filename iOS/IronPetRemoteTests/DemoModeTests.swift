import IronPetKit
import XCTest
@testable import IronPetRemote

private func waitUntil(_ timeout: Double = 10, _ condition: @escaping @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// Counts every call, so a test can show that the demo never reads, writes or deletes the pairing.
private final class CountingCredentialStore: CredentialStore {
    var loads = 0, saves = 0, deletes = 0
    func loadAll() -> PairedDevices { loads += 1; return PairedDevices() }
    func saveAll(_ devices: PairedDevices) throws { saves += 1 }
    func deleteAll() { deletes += 1 }
    func loadForgets() -> [PairedDevice] { [] }
    func saveForgets(_ list: [PairedDevice]) throws {}
}

@MainActor
final class DemoModeTests: XCTestCase {
    private var mac: DemoMac!

    override func setUp() async throws {
        mac = DemoMac()
        mac.replyDelay = .milliseconds(10)
        mac.pieceDelay = .milliseconds(1)
    }

    override func tearDown() async throws { mac.shutdown() }

    // MARK: Sample data

    func testEveryScreenReadsTheSampleDataThroughTheClient() async throws {
        let client = mac.makeClient()
        let suggestions = try await client.suggestions()
        XCTAssertFalse(suggestions.isEmpty)
        let pet = try await client.pet()
        XCTAssertEqual(pet.name, "Ghost")
        XCTAssertEqual(pet.mood, "needsInput", "a session waits for input, so the pet asks for attention")
        let bubbles = try await client.bubbles()
        XCTAssertFalse(bubbles.isEmpty)
        let agents = try await client.agents()
        XCTAssertEqual(Set(agents.map(\.status)), [.needsInput, .running, .done, .failed])
        let agent = try await client.agent(id: agents[0].id)
        XCTAssertNotNil(agent.lastResponse)
        let alerts = try await client.alerts()
        XCTAssertFalse(alerts.isEmpty)
        let brief = try await client.today(kind: "brief"), recap = try await client.today(kind: "recap")
        XCTAssertFalse(brief.isEmpty)
        XCTAssertFalse(recap.isEmpty)

        let chat = try await client.chat(limit: 50)
        XCTAssertFalse(chat.items.isEmpty)
        XCTAssertEqual(chat.approvals.count, 1)
        XCTAssertEqual(chat.hasMore, false)
        let threads = try await client.chatThreads()
        let thread = try await client.chatThread(id: threads[0].id)
        XCTAssertFalse(thread.items.isEmpty)
        let records = try await client.agentRecords()
        XCTAssertEqual(records.first?.isDefault, true)

        let automations = try await client.automations()
        XCTAssertTrue(automations.contains { $0.waitsForApproval })
        let automation = try await client.automation(id: automations[0].id)
        XCTAssertNotNil(automation.definition)
        let history = try await client.automationHistory(id: automations[0].id), log = try await client.automationLog(id: automations[0].id)
        XCTAssertFalse(history.isEmpty)
        XCTAssertFalse(log.isEmpty)

        let meetings = try await client.meetings()
        let summary = try await client.meetingSummary(id: meetings[0].id), transcript = try await client.meetingTranscript(id: meetings[0].id)
        XCTAssertFalse(summary.isEmpty)
        XCTAssertFalse(transcript.isEmpty)
        let meetingState = try await client.meetingState()
        XCTAssertFalse(meetingState.isRecording)

        let memory = try await client.memory()
        XCTAssertFalse(memory.pages.isEmpty)
        let page = try await client.memoryPage(id: memory.pages[0].id)
        XCTAssertFalse(page.facts.isEmpty)

        let status = try await client.screenStatus()
        XCTAssertTrue(status.running)
        let windows = try await client.screenChanges(since: "today")
        let captureID = try XCTUnwrap(windows.flatMap(\.changes).compactMap(RemoteScreenWindow.captureID(in:)).first)
        let capture = try await client.screenCapture(id: captureID)
        XCTAssertNotNil(capture.outline)
        let hits = try await client.screenSearch("notes")
        XCTAssertFalse(hits.isEmpty)

        let settings = try await client.settings(), pets = try await client.pets(), usage = try await client.usage()
        XCTAssertEqual(settings.pet.name, "Ghost")
        XCTAssertFalse(pets.isEmpty)
        XCTAssertFalse(usage.rows.isEmpty)
        let dashboards = try await client.dashboards()
        let view = try await client.dashboardView(id: dashboards[0].id)
        XCTAssertNotNil(view.root)
        let device = try await client.device()
        XCTAssertEqual(device.id, DemoMac.deviceID)
    }

    // S1, S2 (phone side): a dashboard that waits shows its request, and Approve sends exactly the tokens it showed.
    func testAPendingDashboardIsApprovedWithTheTokensItShowed() async throws {
        let model = DashboardsModel(client: mac.makeClient(), events: SharedEventSource(mac), onUnauthorized: {})
        await model.reload()
        let pending = try XCTUnwrap(model.waitingForApproval.first)
        XCTAssertEqual(pending.pendingTokens, ["prompt", "run:vault list", "run:vault status", "run:vault sync", "terminal:vault shell"])
        XCTAssertTrue(pending.canDecide)
        XCTAssertEqual(pending.capabilities.map(\.title), ["Run commands", "Open terminals", "Prompt the pet"])
        await model.approve(pending)
        XCTAssertTrue(model.waitingForApproval.isEmpty)
        XCTAssertNil(model.decisionNotice)
    }

    // S5 (phone side): a decision on a list the Mac no longer has pending is refused, and the phone reloads and says so.
    func testADecisionOnAStaleRequestIsRefusedAndNamed() async throws {
        let model = DashboardsModel(client: mac.makeClient(), events: SharedEventSource(mac), onUnauthorized: {})
        await model.reload()
        var stale = try XCTUnwrap(model.waitingForApproval.first)
        stale.pendingTokens.append("run:vault drop")
        await model.deny(stale)
        XCTAssertNotNil(model.decisionNotice)
        XCTAssertEqual(model.waitingForApproval.count, 1, "nothing was decided")
    }

    func testThePetSheetIsBundledAndDownloadsLikeTheMacs() async throws {
        let client = mac.makeClient()
        let manifest = try await client.assetManifest()
        let sprite = try XCTUnwrap(manifest.first { $0.id == "pet.sprite" }, "the demo serves Ghost's sheet")
        let data = try await client.downloadAsset(sha256: sprite.sha256)
        XCTAssertNotNil(Atlas.load(data: data), "the bundled sheet is one the atlas accepts")
    }

    func testAnUnknownRouteIsA404FromTheDemoAndAnEndedDemoAnswersNothing() async throws {
        let client = mac.makeClient()
        do { _ = try await client.record("meeting_123456"); XCTFail("expected 404") } catch {
            guard case .api(404, _, _)? = error as? ClientError else { return XCTFail("\(error)") }
        }
        mac.shutdown()
        do { _ = try await client.suggestions(); XCTFail("an ended demo answers nothing") } catch {
            guard case .api(404, _, let message)? = error as? ClientError else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "The demo has ended.")
        }
    }

    // MARK: Entering and leaving

    func testEnteringAndLeavingTheDemoLeavesThePairingAndFilesAlone() throws {
        let store = CountingCredentialStore()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DemoModeTests"))
        defaults.removePersistentDomain(forName: "DemoModeTests")
        let app = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertEqual(store.loads, 1, "launch reads the pairing once")

        app.startDemo()
        XCTAssertEqual(app.phase, .demo)
        let demo = try XCTUnwrap(app.demo)
        let backend = TabsBackend.demo(demo)
        XCTAssertNil(backend.outbox, "the demo keeps no outbox file")
        XCTAssertNil(backend.chatCache(), "the demo keeps no chat cache")
        XCTAssertNil(backend.socket, "the demo opens no socket")
        XCTAssertTrue(backend.assetsDirectory.path.hasPrefix(demo.folder.path), "the pet's sheet goes to the demo's temporary folder")
        XCTAssertTrue(backend.client.endpoint.baseURL.host?.hasSuffix(".invalid") == true)
        try FileManager.default.createDirectory(at: backend.assetsDirectory, withIntermediateDirectories: true)

        app.exitDemo()
        XCTAssertEqual(app.phase, .unpaired)
        XCTAssertNil(app.demo)
        XCTAssertEqual(store.loads, 1)
        XCTAssertEqual(store.saves, 0, "the demo never writes the pairing")
        XCTAssertEqual(store.deletes, 0, "the demo never deletes the pairing")
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(DefaultsResumeStore.keyPrefix) }.isEmpty, "no resume point")
        XCTAssertFalse(FileManager.default.fileExists(atPath: demo.folder.path), "the temporary folder is gone")
    }

    func testThePairedPhoneCannotStartTheDemo() throws {
        let device = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://127.0.0.1:47380")!), token: "ipt_x", deviceID: "d")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DemoModeTestsPaired"))
        defaults.removePersistentDomain(forName: "DemoModeTestsPaired")
        let app = AppModel(store: MemoryCredentialStore(device), resumeDefaults: defaults)
        app.startDemo()
        XCTAssertEqual(app.phase, .paired(device))
        XCTAssertNil(app.demo)
    }

    // MARK: Actions

    func testDoneTakesTheItemOffTheInboxAndTellsTheTabs() async throws {
        let client = mac.makeClient()
        var signals = mac.signals().makeAsyncIterator()
        let first = await signals.next()
        XCTAssertEqual(first, .connected)
        let id = try XCTUnwrap(mac.currentSuggestions.first?.id)
        try await client.acceptSuggestion(id: id)
        XCTAssertFalse(mac.currentSuggestions.contains { $0.id == id })
        guard case .event(let event)? = await signals.next() else { return XCTFail("expected an event") }
        XCTAssertEqual(event.kind, RemoteEvent.suggestionsChanged)
    }

    func testAllowingTheApprovalRunsTheTestsAndReplies() async throws {
        let client = mac.makeClient()
        let approval = try XCTUnwrap(mac.currentChat.approvals.first)
        try await client.decide(approval: approval.id, allow: true)
        await waitUntil { !self.mac.currentChat.running }
        let chat = mac.currentChat
        XCTAssertTrue(chat.approvals.isEmpty)
        XCTAssertTrue(chat.items.contains { $0.kind == "tool" && $0.text == "Ran npm test -- checkout" })
        XCTAssertTrue(chat.items.last?.text?.contains("checkout tests pass") == true, chat.items.last?.text ?? "")
    }

    func testASentMessageIsAnsweredInTheChatTab() async throws {
        let client = mac.makeClient()
        let model = ChatModel(client: client, events: SharedEventSource(mac), onUnauthorized: {})
        model.start()
        await waitUntil { !model.items.isEmpty }
        model.draft = "Hello from the test"
        await model.send()
        await waitUntil { model.items.last?.kind == "assistant" && model.snapshot?.running == false && model.outbox.isEmpty }
        XCTAssertTrue(model.items.contains { $0.kind == "user" && $0.text == "Hello from the test" })
        XCTAssertEqual(model.items.last?.text, DemoData.replies[0])
        XCTAssertTrue(model.outbox.isEmpty, "the sent message is matched to the demo's copy and leaves the outbox")
        model.stop()
    }

    func testVoiceSendsTheTranscriptToTheChatAndEndsTheSpokenReply() async throws {
        let channel = DemoVoiceChannel(mac: mac)
        var incoming = channel.incoming().makeAsyncIterator()
        try await channel.send(text: VoiceClientMessage.ttsEnable(true).json)
        try await channel.send(text: VoiceClientMessage.start(id: "v1", mode: .send).json)
        try await channel.send(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: 3200)))
        try await channel.send(text: VoiceClientMessage.end(id: "v1").json)
        guard case .text(let first)? = try await incoming.next() else { return XCTFail("expected a transcript") }
        XCTAssertEqual(VoiceServerMessage.parse(first), .transcript(id: "v1", text: DemoData.voiceTranscript))
        guard case .text(let second)? = try await incoming.next() else { return XCTFail("expected the end of the spoken reply") }
        guard case .ttsEnd? = VoiceServerMessage.parse(second) else { return XCTFail(second) }
        XCTAssertTrue(mac.currentChat.items.contains { $0.kind == "user" && $0.origin == "ios" && $0.text == DemoData.voiceTranscript })
        channel.close()
    }
}
