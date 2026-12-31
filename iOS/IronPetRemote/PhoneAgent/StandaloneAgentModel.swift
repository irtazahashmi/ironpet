import Foundation
import IronPetKit
import Observation

/// Where the phone keeps its choices. They are not secret, so they sit in `UserDefaults`.
struct StandaloneSettings {
    let defaults: UserDefaults
    static let petKey = "standalone.pet"
    static let petNameKey = "standalone.petName"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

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
}

/// What the paired phone keeps on itself: its database with the chats, meetings, memory and inbox it synced, the pet, and the recordings
/// that wait for the server. The phone has no agent and does no speech. The server answers every chat and transcribes every recording.
@MainActor @Observable
final class StandaloneAgentModel {
    /// The pet every device shows: the synced `pet` record, else the pet this phone picked before it was shared, else Ghost.
    private(set) var pet: SyncedPet = .ghost
    /// The name in the synced `pet` record, nil while no device logged a pet. `pet` falls back to the bundled Ghost then, this does not.
    private(set) var recordedPetName: String?
    /// A session of another device opened from the Chats list (sync step 4d). The phone runs no turn in it: it shows the session read-only,
    /// or as a chat with the Mac that runs it while that Mac is reachable.
    private(set) var syncedSession: StoredConversation?

    @ObservationIgnored let memory: LocalMemory
    @ObservationIgnored let inbox: LocalInboxRemote
    @ObservationIgnored let settings: StandaloneSettings
    /// The phone's node id and its chats, meetings, memory and inbox, with their change log.
    @ObservationIgnored let database: StandaloneDatabase
    @ObservationIgnored let chats: LocalChatStore
    /// The chats with Mac sessions, kept while a message in one of them still waits to be sent.
    @ObservationIgnored let sessionChats = SessionChats()
    @ObservationIgnored let meetings: LocalMeetingStore
    /// The compressed audio of the meetings (sync step 7c): a copy of each recording made here, and the audio of meetings other devices
    /// recorded. The Keep recordings setting will age these files out.
    @ObservationIgnored let meetingAudio: PhoneMeetingAudio
    /// The recordings this phone made. Their chunks stay here until the server has them, and the upload model of the paired server sends them.
    @ObservationIgnored let recordings: MeetingRecordingQueue
    /// One recorder and one meetings model for the whole session. A second recorder would close the recording the first one is making.
    @ObservationIgnored private(set) lazy var meetingRecorder = MeetingRecorder.shared(for: recordings)
    @ObservationIgnored private(set) lazy var meetingsModel = StandaloneMeetingsModel(agent: self)
    /// The paired Macs, read at each request. `PhoneCore` sets it to the Macs the phone is paired with.
    @ObservationIgnored var macDevices: @MainActor () -> [PairedDevice] = { [] }

    init(settings: StandaloneSettings = StandaloneSettings(), directory: URL = StandaloneAgentModel.defaultDirectory,
         recordings: MeetingRecordingQueue? = nil) {
        self.settings = settings
        database = StandaloneDatabase(directory: directory)
        chats = LocalChatStore(database: database)
        meetings = LocalMeetingStore(database: database)
        meetingAudio = PhoneMeetingAudio(directory: directory.appendingPathComponent("standalone-meeting-audio", isDirectory: true), database: database)
        let queue = recordings ?? MeetingUploadsModel.defaultRecordings()
        Self.moveLegacyRecordings(from: directory.appendingPathComponent("standalone-recordings", isDirectory: true), into: queue)
        self.recordings = queue
        memory = LocalMemory(database: database)
        // Pages that earlier versions wrote as "About me: <question>" move into the `me` page.
        memory.moveAboutMePages()
        inbox = LocalInboxRemote(database: database)
        mergeLegacyPet()
    }

    /// Recordings an earlier version kept next to its database, and never processed, go to the queue the server's upload model sends.
    private static func moveLegacyRecordings(from legacy: URL, into queue: MeetingRecordingQueue) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: legacy.path), !names.isEmpty else { return }
        let target = URL(fileURLWithPath: queue.folderPath, isDirectory: true)
        try? files.createDirectory(at: target, withIntermediateDirectories: true)
        for name in names where UUID(uuidString: name) != nil {
            try? files.moveItem(at: legacy.appendingPathComponent(name), to: target.appendingPathComponent(name))
        }
        try? files.removeItem(at: legacy)
    }

    /// The files of the phone: its database with the change log, the JSON files it imported or has yet to import, and the recordings.
    /// Tests that start from nothing remove them.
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
}
