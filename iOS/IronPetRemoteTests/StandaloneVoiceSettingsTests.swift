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

    // S9, S10 (#929)
    /// A phone that was never paired, set to transcribe on the phone, with no speech model: the audio of a recording stays in the
    /// queue and the model asks for a model instead of failing. That the recorder starts without the pairing, setting or models is
    /// covered by `RoomRecordingIntentTests`.
    func testARecordingOnAnUnpairedPhoneWithNoSpeechModelKeepsItsAudioForLater() async throws {
        let model = agent()
        model.meetingProcessing = .thisPhone
        XCTAssertFalse(model.speech.transcriptionReady)
        let recording = try model.recordings.begin()
        try model.recordings.append(recording.id, wav: MeetingRecordingFormat.wav(pcm: Data(count: 640)))
        model.recordings.stop(recording.id)
        model.meetingsModel.process()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.recordings.pending.map(\.id), [recording.id], "the audio waits for a model")
        XCTAssertTrue(model.meetingsModel.needsModel)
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

    /// Whisper Large v3 is a row with a size, Download and Remove, is chosen only while downloaded, and falls back to Parakeet otherwise.
    func testWhisperLargeV3DownloadsIsChosenAndFallsBackToParakeet() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra, .whisperTurbo], steps: 1, delay: .milliseconds(1)))
        XCTAssertTrue(models.sizeText(.whisperLargeV3).contains("626"), "the size is shown before the download")
        XCTAssertTrue(SpeechModelCatalog.model(.whisperLargeV3).detail.contains("slower"))
        XCTAssertTrue(SpeechModelCatalog.model(.whisperLargeV3).detail.contains("memory"))
        models.choose(.whisperLargeV3)
        XCTAssertEqual(models.engine, .parakeetUltra, "not downloaded, so Parakeet transcribes")
        models.download(.whisperLargeV3)
        await models.waitForDownloads()
        XCTAssertEqual(models.engine, .whisperLargeV3)
        XCTAssertEqual(VoiceSettingsRows.pickable(models, chosen: .whisperLargeV3).map(\.id), [.parakeetUltra, .whisperTurbo, .whisperLargeV3])
        models.choose(.whisperTurbo)
        XCTAssertEqual(models.engine, .whisperTurbo, "switching to turbo uses turbo")
        await models.remove(.whisperLargeV3)
        XCTAssertEqual(models.state(.whisperLargeV3), .notDownloaded)
        XCTAssertEqual(models.state(.whisperTurbo), .ready, "Remove on large-v3 leaves turbo")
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

    // MARK: Supertonic-3

    /// S4: the picker offers only downloaded models, and the row describes the model before and after the download.
    func testSupertonicIsOfferedInThePickerOnlyOnceItIsOnThePhone() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra, .kokoro], steps: 2, delay: .milliseconds(1)))
        XCTAssertEqual(VoiceSettingsRows.pickableSpeech(models, chosen: .kokoro).map(\.id), [.kokoro])
        let model = SpeechModelCatalog.model(.supertonic3)
        XCTAssertFalse(model.detail.isEmpty)
        XCTAssertEqual(model.rating(for: "en"), .grade(.a))
        XCTAssertEqual(model.speedLevel, .four)
        XCTAssertTrue(models.sizeText(.supertonic3).contains("MB"), "the size is shown before the download")
        models.download(.supertonic3)
        if case .downloading = models.state(.supertonic3) {} else { XCTFail("the download runs, with progress") }
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.supertonic3), .ready)
        XCTAssertEqual(VoiceSettingsRows.pickableSpeech(models, chosen: .kokoro).map(\.id), [.kokoro, .supertonic3])
        XCTAssertTrue(models.sizeText(.supertonic3).contains("MB"), "and after it")
    }

    /// S7: Remove deletes only Supertonic, and the setup's downloads never fetch it.
    func testRemovingSupertonicLeavesTheOtherModels() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra, .kokoro, .supertonic3], steps: 1, delay: .milliseconds(1)))
        await models.remove(.supertonic3)
        XCTAssertEqual(models.state(.supertonic3), .notDownloaded)
        XCTAssertEqual(models.state(.kokoro), .ready)
        XCTAssertEqual(models.state(.parakeetUltra), .ready)
        let fresh = SpeechModelsModel(provider: FixtureSpeechModels(steps: 1, delay: .milliseconds(1)))
        XCTAssertEqual(fresh.state(.supertonic3), .notDownloaded, "nothing fetches it until its own row asks")
    }

    /// S5: only the user's choice changes the model. A missing download leaves it chosen, and Kokoro does not speak instead.
    func testAMissingSupertonicIsNeverReplacedByKokoro() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra, .kokoro], steps: 1, delay: .milliseconds(1)))
        XCTAssertEqual(models.speechModel, .kokoro)
        models.chooseSpeech(.supertonic3)
        XCTAssertEqual(models.speechModel, .supertonic3)
        XCTAssertFalse(models.speechReady, "the chosen model is not downloaded, so replies are not read, and Kokoro is not used instead")
        models.download(.supertonic3)
        await models.waitForDownloads()
        XCTAssertTrue(models.speechReady)
        let agent = agent(models: [.parakeetUltra, .kokoro, .supertonic3])
        agent.voiceSettings.speechModel = .supertonic3
        XCTAssertEqual(agent.speech.speechModel, .supertonic3)
        agent.voiceSettings.dictationLanguage = .german
        XCTAssertEqual(agent.speech.speechModel, .supertonic3, "the dictation language does not change it")
        agent.voiceSettings.speechModel = .kokoro
        XCTAssertEqual(agent.speech.speechModel, .kokoro)
    }

    /// The chosen spoken replies model cannot be removed while it is in use, as on the Mac. Choosing the other one frees it.
    func testTheChosenSpokenRepliesModelCannotBeRemoved() async throws {
        let models = SpeechModelsModel(provider: FixtureSpeechModels(present: [.parakeetUltra, .kokoro, .supertonic3], steps: 1, delay: .milliseconds(1)))
        XCTAssertTrue(models.isInUse(.kokoro), "Kokoro is chosen by default")
        XCTAssertFalse(models.isInUse(.supertonic3))
        await models.remove(.kokoro)
        XCTAssertEqual(models.state(.kokoro), .ready, "Remove did nothing to the model in use")
        models.chooseSpeech(.supertonic3)
        XCTAssertTrue(models.isInUse(.supertonic3))
        XCTAssertFalse(models.isInUse(.kokoro))
        await models.remove(.supertonic3)
        XCTAssertEqual(models.state(.supertonic3), .ready, "the chosen Supertonic stays too")
        await models.remove(.kokoro)
        XCTAssertEqual(models.state(.kokoro), .notDownloaded, "the model that is not in use can go")
        XCTAssertEqual(models.state(.supertonic3), .ready)
        XCTAssertFalse(models.isInUse(.parakeetUltra), "speech to text models are not held by this rule")
    }
}
