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
    func testAllFiveStoresSurviveAModeSwitch() async throws {
        let modes = UsageModeStore(defaults: defaults)
        let model = AppModel(store: MemoryCredentialStore(nil), resumeDefaults: defaults, modeStore: modes)
        model.choose(.standalone)
        let store = MemoryComposioStore()
        let first = agent(store: store)
        first.chats.save(StoredConversation(messages: [.init(role: .user, text: "Plan my week"), .init(role: .assistant, text: "Here is a plan.")]))
        first.meetings.save(LocalMeeting(id: "m1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                        lines: [.init(start: 1, speakerID: 1, speaker: "Anna", text: "Ship it.")], speakers: [], summary: "Ship it."))
        first.composio.saveAPIKey("ck_test")
        _ = first.memory.write(title: "Anna", body: "Leads the Oslo team.")
        guard case .delivered = await first.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }

        model.choose(.remote)
        XCTAssertEqual(model.phase, .unpaired)
        model.choose(.standalone)
        XCTAssertEqual(model.phase, .standalone)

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
}
