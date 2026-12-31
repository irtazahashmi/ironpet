import Foundation
import IronPetKit
import Observation

/// Where the phone keeps its choices. They are not secret, so they sit in `UserDefaults`.
struct StandaloneSettings {
    let defaults: UserDefaults
    static let petKey = "standalone.pet"
    static let petNameKey = "standalone.petName"
    static let meetingProcessingKey = "meetings.processing"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Where this phone's meetings are processed. It stays on this phone: the meeting record carries the choice to other devices.
    var meetingProcessing: MeetingProcessingSetting.Choice {
        get { defaults.string(forKey: Self.meetingProcessingKey).flatMap(MeetingProcessingSetting.Choice.init(rawValue:)) ?? .jobHost }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.meetingProcessingKey) }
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
}

/// What the paired phone keeps on itself: its database with the chats, meetings, memory and inbox it synced, the pet, and the speech and
/// recording state. The phone has no agent. The server answers every chat.
@MainActor @Observable
final class StandaloneAgentModel {
    /// The pet every device shows: the synced `pet` record, else the pet this phone picked before it was shared, else Ghost.
    private(set) var pet: SyncedPet = .ghost
    /// The name in the synced `pet` record, nil while no device logged a pet. `pet` falls back to the bundled Ghost then, this does not.
    private(set) var recordedPetName: String?
    /// A session of another device opened from the Chats list (sync step 4d). The phone runs no turn in it: it shows the session read-only,
    /// or as a chat with the Mac that runs it while that Mac is reachable.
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

    @ObservationIgnored let memory: LocalMemory
    @ObservationIgnored let inbox: LocalInboxRemote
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
    /// One recorder and one meetings model for the whole session. A second recorder would close the recording the first one is making.
    @ObservationIgnored private(set) lazy var meetingRecorder = MeetingRecorder(queue: recordings)
    @ObservationIgnored private(set) lazy var meetingsModel = StandaloneMeetingsModel(agent: self)
    @ObservationIgnored private let directory: URL
    /// The paired Macs, read at each request. `PhoneCore` sets it to the Macs the phone is paired with.
    @ObservationIgnored var macDevices: @MainActor () -> [PairedDevice] = { [] }

    init(settings: StandaloneSettings = StandaloneSettings(), directory: URL = StandaloneAgentModel.defaultDirectory, speech: SpeechModelsModel? = nil) {
        self.settings = settings
        voiceSettings = settings.voice
        meetingProcessing = settings.meetingProcessing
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
        inbox = LocalInboxRemote(database: database)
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

    // MARK: Pet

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

    // MARK: Chats

    /// Opens a session of another device, from the Chats list. It shows read-only, or as a chat with the Mac that runs it.
    func open(sessionID: String) {
        syncedSession = chats.conversation(id: sessionID)
    }

    /// Leaves a synced session, for the Mac's own chat.
    func closeSyncedSession() { syncedSession = nil }

    /// Reads the open synced session again after a sync, so it shows what its device added. A session deleted on its device closes.
    func refreshSyncedSession() {
        guard let open = syncedSession else { return }
        syncedSession = chats.conversation(id: open.id)
    }

    /// Deletes the audio of meetings older than the Keep recordings limit, and shows the change on the meetings screen. The meetings,
    /// transcripts and summaries stay.
    func removeExpiredAudio() {
        guard !MeetingAudioCleanup.run(meetingAudio, keep: database.keepRecordings).isEmpty else { return }
        meetingsModel.reload()
    }

    // MARK: Voice and meetings

    /// Loads the downloaded speech models, so the first voice message does not wait for them.
    func warmUpVoice() async { await speech.warmUp(spokenReplies: settings.voice.spokenReplies) }

    /// The voice socket of this phone: the speech models on the phone. The phone has no agent to answer, so a spoken message gets no reply.
    func makeVoiceChannel() -> any VoiceChannel {
        let settings = settings
        return LocalVoiceChannel(
            transcriber: speech.transcriber,
            synthesizer: speech.speechReady ? speech.synthesizer : nil,
            spokenReplies: { settings.voice.spokenReplies },
            removeFillerWords: { settings.voice.removeFillerWords },
            vocabulary: vocabulary,
            respond: { _ in "" })
    }

    /// The setting for where meetings are processed, with what is installed on this phone now. The phone writes no summaries, so it
    /// never counts as able to process a meeting itself, and a meeting goes to the job host once one is known.
    func processingSetting(hostName: String?) -> MeetingProcessingSetting {
        let models = MeetingProcessingSetting.Models(speechToText: speech.transcriptionReady, diarizer: speech.speakerLabelsReady,
                                                     speakerEmbedding: speech.speakerLabelsReady, summariser: false)
        return MeetingProcessingSetting(chosen: meetingProcessing, models: models, hostName: hostName, hostKnown: database.jobHostNode != nil)
    }

    /// Turns the recordings that wait into meetings. Chunks wait until the speech model is downloaded.
    func meetingProcessor() -> LocalMeetingProcessor {
        let settings = settings
        return LocalMeetingProcessor(
            directory: directory.appendingPathComponent("standalone-meeting-work", isDirectory: true), meetings: meetings,
            transcriber: speech.transcriber, diarizer: speech.speakerLabelsReady ? FluidDiarizer() : nil,
            voices: voices,
            removeFillerWords: { settings.voice.removeFillerWords }, vocabulary: vocabulary,
            notes: { [recordings] in recordings.notes($0) }, audio: meetingAudio, audioEncoder: AACMeetingAudio(),
            // Read when each chunk arrives and when the recording ends: the setting at the end decides.
            place: { [weak self] in await MainActor.run { self?.processingSetting(hostName: nil).effective ?? .thisPhone } })
    }

    /// Whether recordings wait for the speech model on this phone. They do not when the job host processes them.
    var processesMeetingsHere: Bool { processingSetting(hostName: nil).effective == .thisPhone }
}
