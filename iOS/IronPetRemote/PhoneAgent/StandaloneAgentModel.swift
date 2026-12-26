import Foundation
import IronPetKit
import Observation

/// Where the standalone phone keeps its choices. Provider, model and endpoint are not secret, so they sit in `UserDefaults`. Keys never do.
struct StandaloneSettings {
    let defaults: UserDefaults
    static let routingKey = "standalone.routing"
    static let progressKey = "standalone.onboarding"
    static let answersKey = "standalone.aboutYou"
    static let petKey = "standalone.pet"
    static let petNameKey = "standalone.petName"
    static let phoneAgentKey = "phoneAgent.enabled"
    static let meetingProcessingKey = "meetings.processing"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var routing: ModelRouting {
        get { defaults.data(forKey: Self.routingKey).flatMap { try? JSONDecoder().decode(ModelRouting.self, from: $0) } ?? ModelRouting() }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.routingKey) }
    }

    /// Whether the agent on this phone runs. Off until the user turns it on in Settings; a phone that ran on its own starts with it on
    /// (`adoptPhoneAgentSwitch`).
    var phoneAgentEnabled: Bool {
        get { defaults.bool(forKey: Self.phoneAgentKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.phoneAgentKey) }
    }

    /// The first launch of this version decides the switch once. A phone that ran on its own (it stored the standalone mode, or a
    /// routing, a conversation or a pet of its own) already has a key, so its agent starts on. Any other phone starts with it off, so
    /// a phone paired with a computer works as it did.
    static func adoptPhoneAgentSwitch(defaults: UserDefaults = .standard, hadStandaloneData: Bool) {
        guard defaults.object(forKey: phoneAgentKey) == nil else { return }
        let wasStandalone = defaults.string(forKey: "usage-mode") == "standalone" || defaults.data(forKey: routingKey) != nil
        defaults.set(wasStandalone || hadStandaloneData, forKey: phoneAgentKey)
    }

    /// Where this phone's meetings are processed. It stays on this phone: the meeting record carries the choice to other devices.
    var meetingProcessing: MeetingProcessingSetting.Choice {
        get { defaults.string(forKey: Self.meetingProcessingKey).flatMap(MeetingProcessingSetting.Choice.init(rawValue:)) ?? .jobHost }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.meetingProcessingKey) }
    }

    var onboarding: OnboardingProgress? {
        get { defaults.data(forKey: Self.progressKey).flatMap { try? JSONDecoder().decode(OnboardingProgress.self, from: $0) } }
        nonmutating set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.progressKey) }
    }

    /// The pet this phone picked before the pet was shared (`standalone.pet`, `standalone.petName`). Nil when it has none or it was merged.
    var legacyPet: SyncedPet? {
        guard defaults.string(forKey: Self.petKey) != nil || defaults.string(forKey: Self.petNameKey) != nil else { return nil }
        let id = defaults.string(forKey: Self.petKey) ?? "ghost"
        let name = defaults.string(forKey: Self.petNameKey).flatMap { $0.isEmpty ? nil : $0 } ?? "Ghost"
        return SyncedPet(id: id, name: name)
    }

    func clearLegacyPet() {
        defaults.removeObject(forKey: Self.petKey)
        defaults.removeObject(forKey: Self.petNameKey)
    }

    /// The speech model, spoken replies and dictation language.
    var voice: PhoneVoiceSettings {
        get { PhoneVoiceSettingsStore(defaults: defaults).settings }
        nonmutating set { PhoneVoiceSettingsStore(defaults: defaults).settings = newValue }
    }

    var aboutYou: [AboutYouQuestion: AboutYouAnswer] {
        get {
            let raw = defaults.data(forKey: Self.answersKey).flatMap { try? JSONDecoder().decode([String: AboutYouAnswer].self, from: $0) } ?? [:]
            return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in AboutYouQuestion(rawValue: key).map { ($0, value) } })
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })), forKey: Self.answersKey) }
    }
}

/// The agent on a phone that runs on its own: the same loop and tools as the paired phone's agent, with the inbox and the memory kept on
/// the phone. It needs no Mac, no socket and no pairing.
@MainActor @Observable
final class StandaloneAgentModel {
    private(set) var messages: [PhoneChatMessage] = []
    private(set) var isRunning = false
    private(set) var routing: ModelRouting
    private(set) var inboxCount = 0
    /// The agent on this phone is on. Chats on the phone and the phone in the new chat choice exist only while it is.
    var phoneAgentEnabled: Bool { didSet { settings.phoneAgentEnabled = phoneAgentEnabled } }
    /// The pet every device shows: the synced `pet` record, else the pet this phone picked before it was shared, else Ghost.
    private(set) var pet: SyncedPet = .ghost
    /// The name in the synced `pet` record, nil while no device logged a pet. `pet` falls back to the bundled Ghost then, this does not.
    private(set) var recordedPetName: String?
    /// A session of another device opened from the Chats list (sync step 4d). The phone runs no turn in it: it shows the session read-only,
    /// or as a chat with the Mac that runs it while that Mac is reachable. The phone's own open conversation stays as it was underneath.
    private(set) var syncedSession: StoredConversation?
    /// What the phone does with speech. Changing it saves it, and the next recording or reply uses it.
    var voiceSettings: PhoneVoiceSettings {
        didSet {
            settings.voice = voiceSettings
            if voiceSettings.transcriptionModel != oldValue.transcriptionModel { speech.choose(voiceSettings.transcriptionModel) }
            if voiceSettings.speechModel != oldValue.speechModel { speech.chooseSpeech(voiceSettings.speechModel) }
        }
    }
    /// Where this phone's meetings are processed. `processingSetting` says whether the phone itself is offered.
    var meetingProcessing: MeetingProcessingSetting.Choice { didSet { settings.meetingProcessing = meetingProcessing } }

    @ObservationIgnored let keys: any AgentKeyStoring
    @ObservationIgnored let composio: PhoneComposioModel
    /// Whether the agent asks before it sends, and the tools it may run without a card. Every turn, from the chat, voice mode or the Action button, asks through `approvals`.
    let approvalPolicy: PhoneApprovalPolicy
    @ObservationIgnored let approvals: ComposioApprovalCenter
    @ObservationIgnored let memory: LocalMemory
    @ObservationIgnored let inbox: PhoneInbox
    @ObservationIgnored let settings: StandaloneSettings
    @ObservationIgnored let speech: SpeechModelsModel
    /// The phone's node id and its chats, meetings, memory and inbox, with their change log.
    @ObservationIgnored let database: StandaloneDatabase
    /// The phone's named voices, kept in step with the change log so they sync to the paired Macs.
    @ObservationIgnored let voices: StandaloneVoices
    /// The phone's word list as its agent's tools use it. It syncs to the paired Macs.
    @ObservationIgnored let wordList: LocalWordList
    /// The same table as the editor in Settings and the transcription paths read it: `phoneWords` for the rows, `vocabulary` for the prompt and correction.
    @ObservationIgnored let phoneWords: PhoneWordList
    @ObservationIgnored let vocabulary: SpokenVocabulary
    /// The rows of Settings → Voice → Word list. One for the whole session, so the count in Voice and the list agree.
    @ObservationIgnored private(set) lazy var wordListModel = WordListModel(list: phoneWords)
    @ObservationIgnored let chats: LocalChatStore
    /// The chats with Mac sessions, kept while a message in one of them still waits to be sent.
    @ObservationIgnored let sessionChats = SessionChats()
    @ObservationIgnored let meetings: LocalMeetingStore
    /// The compressed audio of the meetings (sync step 7c): a copy of each recording made here, and the audio of meetings other devices
    /// recorded. The Keep recordings setting will age these files out.
    @ObservationIgnored let meetingAudio: PhoneMeetingAudio
    @ObservationIgnored let recordings: MeetingRecordingQueue
    /// The phone's own chat as the shared chat screen reads it: the `ChatModel` a computer's session uses, over a server that answers
    /// from this agent. The agent reads photos, so the composer attaches photos and no other files.
    @ObservationIgnored private(set) lazy var phoneChat: ChatModel = {
        let server = PhoneChatServer(agent: self)
        chatServer = server
        let chat = ChatModel(client: server.makeClient(), events: server.events, onUnauthorized: {})
        chat.canAttachFiles = false
        chat.hasSettings = false
        chat.sessionDevice = RemoteDeviceLabel(name: PhoneDeviceName().current, symbol: SharedSymbols.sourceIPhone)
        return chat
    }()
    @ObservationIgnored private(set) var chatServer: PhoneChatServer?
    /// One recorder and one meetings model for the whole session. A second recorder would close the recording the first one is making.
    @ObservationIgnored private(set) lazy var meetingRecorder = MeetingRecorder(queue: recordings)
    @ObservationIgnored private(set) lazy var meetingsModel = StandaloneMeetingsModel(agent: self)
    @ObservationIgnored private(set) var conversationID = UUID().uuidString
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let transport: any AgentTransport
    @ObservationIgnored private let fetcher: any WebFetching
    @ObservationIgnored private let calendar: any DeviceCalendarHost
    @ObservationIgnored private var history: [AgentTurn] = []
    @ObservationIgnored private var task: Task<String, Never>?
    /// The paired Macs, read at each request. `PhoneCore` sets it to the Macs the phone is paired with.
    @ObservationIgnored var macDevices: @MainActor () -> [PairedDevice] = { [] }
    /// The Mac tools of the request that runs now, to name each tool row's device.
    @ObservationIgnored private var macTools = MacTools.empty

    /// A phone that set its provider and model on the old Phone agent screen, and never on its own Settings, keeps them: they become the
    /// model of its chat. The key was in the Keychain under the same provider, so it is there already.
    static func adoptPhoneAgentConfig(defaults: UserDefaults = .standard) {
        guard defaults.data(forKey: StandaloneSettings.routingKey) == nil, defaults.string(forKey: PhoneAgentSettings.providerKey) != nil else { return }
        var routing = ModelRouting()
        routing.chat = PhoneAgentSettings(defaults: defaults).config
        StandaloneSettings(defaults: defaults).routing = routing
    }

    init(keys: any AgentKeyStoring = KeychainAgentKeyStore(), composio: PhoneComposioModel? = nil, settings: StandaloneSettings = StandaloneSettings(), directory: URL = StandaloneAgentModel.defaultDirectory,
         transport: any AgentTransport = URLSessionAgentTransport(), fetcher: any WebFetching = URLSessionWebFetcher(), calendar: any DeviceCalendarHost = EventKitCalendar(),
         speech: SpeechModelsModel? = nil) {
        self.keys = keys
        self.composio = composio ?? PhoneComposioModel()
        self.settings = settings
        approvalPolicy = PhoneApprovalPolicy(defaults: settings.defaults)
        approvals = ComposioApprovalCenter(policy: approvalPolicy)
        self.transport = transport
        self.fetcher = fetcher
        self.calendar = calendar
        routing = settings.routing
        voiceSettings = settings.voice
        meetingProcessing = settings.meetingProcessing
        phoneAgentEnabled = settings.phoneAgentEnabled
        self.directory = directory
        self.speech = speech ?? SpeechModelsModel()
        self.speech.choose(settings.voice.transcriptionModel)
        self.speech.chooseSpeech(settings.voice.speechModel)
        database = StandaloneDatabase(directory: directory)
        // Before the first sync, so voices that arrive from a Mac are stored.
        voices = StandaloneVoices(database: database, url: directory.appendingPathComponent("standalone-voices.enc"), key: { VoiceKeychain.key() })
        chats = LocalChatStore(database: database)
        meetings = LocalMeetingStore(database: database)
        meetingAudio = PhoneMeetingAudio(directory: directory.appendingPathComponent("standalone-meeting-audio", isDirectory: true), database: database)
        recordings = MeetingRecordingQueue(folder: directory.appendingPathComponent("standalone-recordings", isDirectory: true))
        memory = LocalMemory(database: database)
        // After the voices, so the key that seals a term in the change log is attached when the list logs one.
        let words = PhoneWordList(database: database)
        phoneWords = words
        wordList = LocalWordList(list: words)
        let remembered = memory
        vocabulary = SpokenVocabulary(wordList: words, entityNames: { ((try? remembered.pages()) ?? []).map(\.name) })
        // Pages that earlier versions wrote as "About me: <question>" move into the `me` page.
        memory.moveAboutMePages()
        inbox = PhoneInbox(store: MemoryInboxQueueStore(), remote: LocalInboxRemote(database: database))
        openLastConversation()
        mergeLegacyPet()
    }

    /// The files of the standalone phone: its database with the change log, the JSON files it imported or has yet to import, and the
    /// recordings. Tests that start from nothing remove them.
    nonisolated static func removeFiles(in directory: URL = defaultDirectory) {
        for name in StandaloneDatabase.legacyFiles + ["standalone-recordings", "standalone-meeting-work", "standalone-meeting-audio", "standalone-voices.enc"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        StandaloneDatabase.removeFiles(in: directory)
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// The chat can answer once the provider it uses has a key (and, for a compatible endpoint, a base URL).
    var canChat: Bool { Self.ready(routing.chat, keys: keys) }

    static func ready(_ config: AgentConfig, keys: any AgentKeyStoring) -> Bool {
        guard keys.hasKey(for: config.provider), !config.model.isEmpty else { return false }
        return config.provider != .compatible || ChatCompletionsAdapter.endpoint(baseURL: config.baseURL) != nil
    }

    // MARK: Pet

    /// A phone with no computer paired picks its own pet. With one, the computer's pet is the pet and nothing is asked.
    var asksForPet: Bool { macDevices().isEmpty }

    /// The user picked a pet on an unpaired phone. It becomes the shared pet, so a computer paired later takes the newer of the two.
    func choosePet(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = SyncedPet(id: id, name: trimmed.isEmpty ? SyncedPet.ghost.name : trimmed)
        database.setPet(next)
        settings.clearLegacyPet()
        pet = next
        recordedPetName = next.name
    }

    /// Reads the pet again after a sync brought a computer's, and merges the pet this phone stored before the pet was shared.
    func mergeLegacyPet() {
        if let legacy = settings.legacyPet {
            let synced = database.peers.all().contains { $0.lastSuccess != nil }
            if database.mergeLegacyPet(legacy, computerSynced: !macDevices().isEmpty && synced) { settings.clearLegacyPet() }
        }
        let record = database.pet
        recordedPetName = record?.name
        pet = record ?? settings.legacyPet ?? .ghost
    }

    // MARK: Settings

    func setRouting(_ next: ModelRouting) {
        routing = next
        settings.routing = next
    }

    func saveKey(_ key: String, for provider: AgentProvider) throws { try keys.setKey(key, for: provider) }

    // MARK: Conversation

    /// `spoken` marks text that was dictated or sent in voice mode.
    func send(_ text: String, photos: [AgentImage] = [], spoken: Bool = false) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isRunning else { return }
        task = Task { [weak self] in await self?.perform(message, photos: photos, spoken: spoken) ?? "" }
    }

    /// The bytes of photo `index` on the line `id`, from memory for the open turn or from the store for a line read back.
    func photo(ofMessage id: String, at index: Int) -> AgentImage? {
        guard let message = messages.first(where: { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }), index >= 0, index < message.photoCount else { return nil }
        if index < message.photos.count { return message.photos[index] }
        let stored = chats.photos(of: message.id.uuidString)
        return index < stored.count ? stored[index] : nil
    }

    /// Sends what the user said aloud and returns the reply, for voice mode to read. A turn that fails shows its error in the chat and
    /// returns nothing.
    func run(_ text: String) async -> String {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isRunning else { return "" }
        let turn = Task { await self.perform(message, spoken: true) }
        task = turn
        return await turn.value
    }

    /// One turn of the conversation. Returns the text of the reply.
    private func perform(_ message: String, photos: [AgentImage] = [], spoken: Bool = false) async -> String {
        guard canChat else {
            messages.append(.init(role: .error, text: "Connect a provider with an API key and a model in Settings first."))
            return ""
        }
        let turnStart = messages.count
        let conversation = conversationID
        messages.append(.init(role: .user, text: message, photos: photos, photoCount: photos.count))
        messages.append(.init(role: .assistant, text: ""))
        isRunning = true
        saveConversation()
        let config = routing.config(for: .chat)
        let history = history
        var reply = ""
        // The Macs that answer now give their tools to this request. One that is off has none, and nothing waits for it.
        macTools = await loadMacTools()
        do {
            let added = try await makeLoop(macTools: macTools).run(WordListAgent.marked(message, spoken: spoken), images: photos, history: history, config: config) { event in
                Task { @MainActor [weak self] in self?.apply(event) }
            }
            await MainActor.run {}
            if !Task.isCancelled { self.history = history + added }
            // Only this turn's rows count, so a turn with no text does not read the previous reply aloud again.
            reply = Task.isCancelled || conversation != conversationID ? "" : messages.dropFirst(turnStart).last { $0.role == .assistant && !$0.text.isEmpty }?.text ?? ""
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            if conversation == conversationID { messages.append(.init(role: .error, text: error.localizedDescription)) }
        }
        dropEmptyAssistantRow()
        isRunning = false
        saveConversation()
        inboxCount = (try? await inbox.items().count) ?? 0
        return reply
    }

    /// Deletes the audio of meetings older than the Keep recordings limit, and shows the change on the meetings screen. The meetings,
    /// transcripts and summaries stay.
    func removeExpiredAudio() {
        guard !MeetingAudioCleanup.run(meetingAudio, keep: database.keepRecordings).isEmpty else { return }
        meetingsModel.reload()
    }

    /// Reads the inbox count again, after a sync brought items from the Mac.
    func refreshInboxCount() {
        Task { inboxCount = (try? await inbox.items().count) ?? 0 }
    }

    func cancelRun() { approvals.answer(false); task?.cancel() }

    /// Starts a new conversation. The one that was open stays in the history.
    func newConversation() {
        syncedSession = nil
        approvals.answer(false)
        task?.cancel()
        saveConversation()
        history = []
        messages = []
        conversationID = UUID().uuidString
    }

    /// Opens a conversation from the history. A session of another device opens as `syncedSession`, and a running turn of the phone's
    /// own goes on.
    func open(_ conversation: StoredConversation) {
        if let owner = conversation.owner, owner != database.nodeID {
            syncedSession = conversation
            return
        }
        syncedSession = nil
        approvals.answer(false)
        task?.cancel()
        conversationID = conversation.id
        messages = conversation.messages.map { .init(id: UUID(uuidString: $0.id) ?? UUID(), role: Self.role($0.role), text: $0.text, run: $0.run, photoCount: $0.photoCount) }
        history = chats.turns(of: conversation)
    }

    /// Opens the session with this id from the store, the phone's own or a synced one, as the Chats list does.
    func open(sessionID: String) {
        guard let conversation = chats.conversation(id: sessionID) else { return }
        open(conversation)
    }

    /// Leaves a synced session for the phone's own open conversation.
    func closeSyncedSession() { syncedSession = nil }

    /// Reads the open synced session again after a sync, so it shows what its device added. A session deleted on its device closes.
    func refreshSyncedSession() {
        guard let open = syncedSession else { return }
        syncedSession = chats.conversation(id: open.id)
    }

    private func openLastConversation() {
        if let last = chats.current() { open(last) }
    }

    /// Writes the open conversation to disk, so a restart or a trip through the computer mode finds it again.
    func saveConversation() {
        chats.save(StoredConversation(id: conversationID, updated: Date(), messages: messages.map {
            .init(id: $0.id.uuidString, role: Self.storedRole($0.role), text: $0.text, run: $0.run, photos: $0.photos, photoCount: $0.photoCount)
        }))
    }

    private static func role(_ stored: StoredChatMessage.Role) -> PhoneChatMessage.Role {
        switch stored { case .user: .user; case .assistant: .assistant; case .tool: .tool; case .error: .error }
    }

    private static func storedRole(_ role: PhoneChatMessage.Role) -> StoredChatMessage.Role {
        switch role { case .user: .user; case .assistant: .assistant; case .tool: .tool; case .error: .error }
    }

    /// Saves what the user said about themselves as facts of the `me` page, the page the Mac keeps for the user, so pairing joins the
    /// two. Pages that earlier versions wrote as "About me: <question>" move into it first. Returns how many answers are on the page.
    func saveAboutYou(_ answers: [AboutYouQuestion: AboutYouAnswer]) -> Int {
        memory.moveAboutMePages()
        let facts = AboutYouQuestion.allCases.compactMap { question -> (lead: String, fact: String)? in
            guard let answer = answers[question], !answer.isEmpty else { return nil }
            return (question.memoryLead, answer.fact(for: question))
        }
        return memory.saveAboutYou(facts) ?? 0
    }

    // MARK: Voice and meetings

    /// Loads the downloaded speech models, so the first voice message does not wait for them.
    func warmUpVoice() async { await speech.warmUp(spokenReplies: settings.voice.spokenReplies) }

    /// The voice socket of this phone: the speech models on the phone, and the agent on the other side of it.
    func makeVoiceChannel() -> any VoiceChannel {
        let settings = settings
        return LocalVoiceChannel(
            transcriber: speech.transcriber,
            synthesizer: speech.speechReady ? speech.synthesizer : nil,
            spokenReplies: { settings.voice.spokenReplies },
            removeFillerWords: { settings.voice.removeFillerWords },
            vocabulary: vocabulary,
            respond: { [weak self] text in await self?.run(text) ?? "" })
    }

    /// The setting for where meetings are processed, with what is installed on this phone now. The summariser counts when the summary
    /// model's provider has a key.
    func processingSetting(hostName: String?) -> MeetingProcessingSetting {
        let summary = routing.summary ?? routing.chat
        let models = MeetingProcessingSetting.Models(speechToText: speech.transcriptionReady, diarizer: speech.speakerLabelsReady,
                                                     speakerEmbedding: speech.speakerLabelsReady, summariser: keys.hasKey(for: summary.provider))
        return MeetingProcessingSetting(chosen: meetingProcessing, models: models, hostName: hostName, hostKnown: database.jobHostNode != nil)
    }

    /// Turns the recordings that wait into meetings. Chunks wait until the speech model is downloaded.
    func meetingProcessor() -> LocalMeetingProcessor {
        let settings = settings, keys = keys, transport = transport
        return LocalMeetingProcessor(
            directory: directory.appendingPathComponent("standalone-meeting-work", isDirectory: true), meetings: meetings,
            transcriber: speech.transcriber, diarizer: speech.speakerLabelsReady ? FluidDiarizer() : nil,
            makeSummarizer: { MeetingSummarizer(transport: transport, keys: keys, routing: settings.routing) },
            voices: voices,
            removeFillerWords: { settings.voice.removeFillerWords }, vocabulary: vocabulary,
            notes: { [recordings] in recordings.notes($0) }, audio: meetingAudio, audioEncoder: AACMeetingAudio(),
            // Read when each chunk arrives and when the recording ends: the setting at the end decides.
            place: { [weak self] in await MainActor.run { self?.processingSetting(hostName: nil).effective ?? .thisPhone } })
    }

    /// Whether recordings wait for the speech model on this phone. They do not when the job host processes them.
    var processesMeetingsHere: Bool { processingSetting(hostName: nil).effective == .thisPhone }

    /// The tools of the phone agent. The app tools exist only while Composio is signed in, so the model is never offered a tool that would fail at once.
    func makeTools() -> [any AgentTool] {
        var tools: [any AgentTool] = InboxTools.all(inbox) + MemoryTools.all(memory) + [MemoryWriteTool(memory), DateTimeTool(), WebFetchTool(fetcher)]
            + CalendarTools.all(calendar) + WordListTools.all(wordList) + [PhoneAgentSkills.LoadTool(PhoneAgentSkills.bundled)]
        if composio.isSignedIn { tools += ComposioTools.all(PhoneComposioCalls(model: composio), approver: approvals) }
        return tools
    }

    /// The tools of the paired Macs that answer now. A Mac's own rules decide each call, so the phone adds no check of its own.
    func loadMacTools() async -> MacTools {
        let targets = macDevices().map { device in
            MacToolTarget(deviceID: device.deviceID, name: device.name ?? device.endpoint.baseURL.host ?? "Mac",
                          remote: IronPetClient(endpoint: device.endpoint, token: device.token, node: database.nodeID))
        }
        guard !targets.isEmpty else { return .empty }
        return await MacTools.load(targets, approver: approvals)
    }

    func makeLoop(macTools: MacTools = .empty) -> AgentLoop {
        let tools = makeTools() + macTools.tools
        let hasApps = composio.isSignedIn
        return AgentLoop(transport: transport, keys: keys, tools: tools,
                         system: PhoneAgentPrompt.system(skills: PhoneAgentSkills.bundled, name: pet.name, standalone: true, apps: hasApps, macs: macTools.promptNote))
    }

    private func apply(_ event: AgentLoopEvent) {
        switch event {
        case .text(let piece):
            if messages.last?.role == .assistant { messages[messages.count - 1].text += piece } else { messages.append(.init(role: .assistant, text: piece)) }
        case .toolStarted(let name):
            dropEmptyAssistantRow()
            let node = database.nodeID
            if var run = macTools.run(forToolNamed: name) {
                // A Mac's tool: the phone asked, and the Mac runs it.
                run.askedNode = node
                messages.append(.init(role: .tool, text: PhoneChatMessage.toolLabel(run.name ?? name, mac: macTools.macName(forToolNamed: name)), run: run))
            } else {
                // The phone runs its own tools, so it asked for the call and ran it.
                messages.append(.init(role: .tool, text: PhoneChatMessage.toolLabel(name),
                                      run: ToolRun(name: name, askedNode: node, askedAgent: ToolRun.defaultAgent, ranNode: node)))
            }
        case .toolFinished:
            messages.append(.init(role: .assistant, text: ""))
        }
    }

    private func dropEmptyAssistantRow() {
        while let last = messages.last, last.role == .assistant, last.text.isEmpty { messages.removeLast() }
    }
}
