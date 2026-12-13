import IronPetKit
import XCTest
@testable import IronPetRemote

/// Keeps a Composio credential in memory, so a test can open a second model over the same account.
private final class MemoryComposioStore: ComposioCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credential: ComposioCredential?
    func load() -> ComposioCredential? { lock.withLock { credential } }
    func save(_ credential: ComposioCredential) -> Bool { lock.withLock { self.credential = credential }; return true }
    func delete() { lock.withLock { credential = nil } }
}

@MainActor
final class StandaloneVoiceSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        let name = "standalone-voice-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func agent(store: MemoryComposioStore = MemoryComposioStore(), models: Set<SpeechModelID> = []) -> StandaloneAgentModel {
        StandaloneAgentModel(keys: MemoryAgentKeyStore(), composio: PhoneComposioModel(store: store, transport: { _ in throw URLError(.notConnectedToInternet) }),
                             settings: StandaloneSettings(defaults: defaults), directory: directory,
                             speech: SpeechModelsModel(provider: FixtureSpeechModels(present: models, steps: 2, delay: .milliseconds(1))))
    }

    /// S10: chats, meeting transcripts, app connections, inbox and memory are all still there after standalone, paired and back.
    func testAllFiveStoresSurviveTheUpdateToOneApp() async throws {
        let model = AppModel(store: MemoryCredentialStore(nil), resumeDefaults: defaults)
        let store = MemoryComposioStore()
        let first = agent(store: store)
        first.chats.save(StoredConversation(messages: [.init(role: .user, text: "Plan my week"), .init(role: .assistant, text: "Here is a plan.")]))
        first.meetings.save(LocalMeeting(id: "m1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                        lines: [.init(start: 1, speakerID: 1, speaker: "Anna", text: "Ship it.")], speakers: [], summary: "Ship it."))
        first.composio.saveAPIKey("ck_test")
        _ = first.memory.write(title: "Anna", body: "Leads the Oslo team.")
        guard case .delivered = await first.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }
        XCTAssertEqual(model.phase, .unpaired, "no computer is paired, so the tabs run on the phone")

        let again = agent(store: store)
        XCTAssertEqual(again.messages.map(\.text), ["Plan my week", "Here is a plan."], "the conversation opens again")
        XCTAssertEqual(again.meetings.meetings().map(\.id), ["m1"])
        XCTAssertEqual(again.meetings.meetings().first?.summary, "Ship it.")
        XCTAssertTrue(again.composio.isSignedIn, "the app connection is still signed in")
        let found = try await again.memory.search("anna")
        XCTAssertTrue(found.contains("Anna"))
        let items = try await again.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
    }

    func testTheConversationInTheChatIsSavedAsItGoesAndANewOneKeepsTheOld() throws {
        let first = agent()
        first.chats.save(StoredConversation(id: "old", messages: [.init(role: .user, text: "one")]))
        let second = agent()
        XCTAssertEqual(second.conversationID, "old", "the last conversation opens")
        second.newConversation()
        XCTAssertNotEqual(second.conversationID, "old")
        XCTAssertTrue(second.messages.isEmpty)
        XCTAssertEqual(second.chats.conversations().map(\.id), ["old"], "the old conversation stays in the history")
    }

    /// The JSON files of an earlier version open in the screens as they were, from the phone's database, and a reopened conversation
    /// logs no line twice.
    func testAnUpdatedPhoneShowsItsJSONDataFromTheDatabase() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chats = #"[{"id":"c1","updated":800000000,"messages":[{"role":"user","text":"Plan my week"},{"role":"assistant","text":"Here is a plan."}]}]"#
        try Data(chats.utf8).write(to: directory.appendingPathComponent("standalone-chats.json"))
        try JSONEncoder().encode([LocalMemoryPage(id: "page-1", title: "Anna", body: "Leads the Oslo team.")])
            .write(to: directory.appendingPathComponent("standalone-memory.json"))
        try JSONEncoder().encode([LocalInboxRecord(id: "phone-1", title: "Call Anna")]).write(to: directory.appendingPathComponent("standalone-inbox.json"))
        try JSONEncoder().encode([LocalMeeting(id: "m1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60, lines: [], speakers: [],
                                               summary: "Ship it.")]).write(to: directory.appendingPathComponent("standalone-meetings.json"))

        let model = agent()
        XCTAssertEqual(model.messages.map(\.text), ["Plan my week", "Here is a plan."])
        XCTAssertEqual(model.meetingsModel.meetings.map(\.summary), ["Ship it."])
        let items = try await model.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
        let page = try await model.memory.page("page-1")
        XCTAssertTrue(page.contains("Oslo"))
        XCTAssertNotNil(model.database.nodeID)

        let logged = try model.database.changes().count
        model.saveConversation()
        XCTAssertEqual(try agent().database.changes().count, logged, "the lines keep their ids, so saving again logs nothing")
    }

    /// Erasing the standalone data removes the database with its log, so the next launch starts empty as a new node.
    func testRemovingTheFilesRemovesTheDatabaseAndItsLog() throws {
        var model: StandaloneAgentModel? = agent()
        model?.chats.save(StoredConversation(messages: [.init(role: .user, text: "one")]))
        let node = model?.database.nodeID
        model = nil
        StandaloneAgentModel.removeFiles(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(StandaloneDatabase.fileName).path))
        let fresh = agent()
        XCTAssertTrue(fresh.chats.conversations().isEmpty)
        XCTAssertTrue(try fresh.database.changes().isEmpty)
        XCTAssertNotEqual(fresh.database.nodeID, node)
    }

    /// S11: the voice settings and the app connections change, persist and take effect.
    func testVoiceSettingsPersistAndReachTheVoiceChannel() async throws {
        let first = agent()
        XCTAssertEqual(first.voiceSettings, PhoneVoiceSettings())
        first.voiceSettings.spokenReplies = false
        first.voiceSettings.dictationLanguage = .serbian
        let second = agent()
        XCTAssertFalse(second.voiceSettings.spokenReplies, "a new model reads what the old one saved")
        XCTAssertEqual(second.voiceSettings.dictationLanguage, .serbian)
        XCTAssertEqual(second.settings.voice.dictationLanguage, .serbian, "the voice channel reads the same stored value")
        XCTAssertTrue(first.voiceSettings.removeFillerWords, "Remove filler words defaults to on")
        first.voiceSettings.removeFillerWords = false
        XCTAssertFalse(agent().voiceSettings.removeFillerWords)
        XCTAssertFalse(agent().settings.voice.removeFillerWords, "the voice channel reads the same stored value")
        first.voiceSettings.removeFillerWords = true
        XCTAssertEqual(first.voiceSettings.keepVoiceReady, .tenMinutes, "Keep voice ready defaults to 10 minutes")
        first.voiceSettings.keepVoiceReady = .oneHour
        XCTAssertEqual(agent().voiceSettings.keepVoiceReady, .oneHour)
    }

    func testChangingAppConnectionsTakesEffect() {
        let store = MemoryComposioStore()
        let first = agent(store: store)
        XCTAssertFalse(first.composio.isSignedIn)
        first.composio.saveAPIKey("ck_test")
        XCTAssertTrue(first.composio.isSignedIn)
        XCTAssertNotNil(store.load(), "the connection is stored")
        first.composio.signOut()
        XCTAssertFalse(first.composio.isSignedIn)
        XCTAssertNil(store.load())
    }

    func testTheSpeechModelDownloadsWithProgressAndCanBeRemoved() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(steps: 2, delay: .milliseconds(1)))
        XCTAssertEqual(models.state(.parakeetUltra), .notDownloaded)
        XCTAssertFalse(models.transcriptionReady)
        models.download(.parakeetUltra)
        if case .downloading = models.state(.parakeetUltra) {} else { XCTFail("a download that was asked for is running") }
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.parakeetUltra), .ready)
        XCTAssertTrue(models.transcriptionReady)
        await models.remove(.parakeetUltra)
        XCTAssertEqual(models.state(.parakeetUltra), .notDownloaded)
    }

    func testAFailedDownloadShowsItsReasonAndCanBeRetried() async throws {
        let provider = FixtureSpeechModels(steps: 1, delay: .milliseconds(1))
        provider.failure = "No space left."
        let models = SpeechModelsModel(provider: provider)
        models.download(.kokoro)
        await models.waitForDownloads()
        guard case .failed(let message) = models.state(.kokoro) else { return XCTFail("the download failed") }
        XCTAssertTrue(message.contains("No space left."))
        models.download(.kokoro)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.kokoro), .ready)
    }

    // MARK: Whisper Turbo

    /// S5: Whisper Turbo is a row with Download, progress, a size and Remove, and the picker lists the engines that are on the phone.
    func testWhisperTurboDownloadsAndIsOfferedInThePickerOnceItIsOnThePhone() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra], steps: 2, delay: .milliseconds(1)))
        XCTAssertEqual(VoiceSettingsRows.pickable(models, chosen: .parakeetUltra).map(\.id), [.parakeetUltra])
        XCTAssertEqual(models.state(.whisperTurbo), .notDownloaded)
        XCTAssertTrue(models.sizeText(.whisperTurbo).contains("632"), "the size is shown before the download")
        models.download(.whisperTurbo)
        if case .downloading = models.state(.whisperTurbo) {} else { XCTFail("the download runs") }
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.whisperTurbo), .ready)
        XCTAssertEqual(VoiceSettingsRows.pickable(models, chosen: .parakeetUltra).map(\.id), [.parakeetUltra, .whisperTurbo])
        await models.remove(.whisperTurbo)
        XCTAssertEqual(models.state(.whisperTurbo), .notDownloaded)
        XCTAssertEqual(models.state(.parakeetUltra), .ready, "Remove on one row leaves the other model")
    }

    /// The default stays Parakeet, and choosing Whisper counts only while its files are on the phone.
    func testTheChosenEngineIsWhisperOnlyWhileItIsDownloaded() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra], steps: 1, delay: .milliseconds(1)))
        XCTAssertEqual(models.engine, .parakeetUltra)
        models.choose(.whisperTurbo)
        XCTAssertEqual(models.engine, .parakeetUltra, "Whisper is not downloaded, so Parakeet transcribes")
        models.download(.whisperTurbo)
        await models.waitForDownloads()
        XCTAssertEqual(models.engine, .whisperTurbo)
        XCTAssertTrue(models.transcriptionReady)
        await models.remove(.whisperTurbo)
        XCTAssertEqual(models.engine, .parakeetUltra, "removing the model drops back to Parakeet")
        XCTAssertTrue(models.transcriptionReady)
    }

    func testTheAgentPassesTheSettingsChoiceToTheSpeechModels() async throws {
        let agent = agent(models: [.parakeetUltra, .whisperTurbo])
        XCTAssertEqual(agent.speech.engine, .parakeetUltra)
        agent.voiceSettings.transcriptionModel = .whisperTurbo
        XCTAssertEqual(agent.speech.engine, .whisperTurbo, "the next message uses Whisper")
        agent.voiceSettings.transcriptionModel = .parakeetUltra
        XCTAssertEqual(agent.speech.engine, .parakeetUltra, "and switching back uses Parakeet")
    }

    /// S2: the model shows that it is preparing while the transcriber reports its load.
    func testThePreparingStateFollowsTheTranscriber() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels())
        XCTAssertFalse(models.whisperPreparing)
        models.preparingRelay.report(true)
        for _ in 0..<50 where !models.whisperPreparing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(models.whisperPreparing)
        models.preparingRelay.report(false)
        for _ in 0..<50 where models.whisperPreparing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(models.whisperPreparing)
    }
}
