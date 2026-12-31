import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// A meeting as a client that cannot read the Mac's folders sees it.
package struct MeetingInfo: Codable, Equatable, Identifiable {
    package init(id: String, date: Date, preview: String, hasSummary: Bool, hasTranscript: Bool, hasAudio: Bool, active: Bool, ref: String? = nil,
                         room: Bool? = nil, title: String? = nil, device: ChatDeviceLabel? = nil) {
        self.id = id
        self.device = device
        self.title = title
        self.ref = ref
        self.date = date
        self.preview = preview
        self.hasSummary = hasSummary
        self.hasTranscript = hasTranscript
        self.hasAudio = hasAudio
        self.active = active
        self.room = room
    }

    package var id: String
    package var date: Date
    /// The first line of the summary that is not a heading, or of the transcript.
    package var preview: String
    package var hasSummary: Bool
    package var hasTranscript: Bool
    /// The audio chunks are still there, so the transcript can be made again.
    package var hasAudio: Bool
    /// The meeting is being recorded or summarized now.
    package var active: Bool
    /// The meeting's public id (`meeting_…`), from its marker file in the folder.
    package var ref: String?
    /// True for a meeting recorded in a room. Absent from a Mac that does not know about rooms.
    package var room: Bool?
    /// The title the user accepted or typed. Absent until then, and the list shows the date.
    package var title: String?
    /// The device that recorded the meeting. Absent from a Mac that does not sync meetings.
    package var device: ChatDeviceLabel?
}

package enum MeetingText: String, Codable {
    case summary, transcript
}

package struct MeetingTextRequest: Codable, Equatable {
    package init(id: String, kind: MeetingText) {
        self.id = id
        self.kind = kind
    }

    package var id: String
    package var kind: MeetingText
}

package enum MeetingRegeneration: String, Codable {
    /// Transcribe every saved chunk again, then summarize.
    case full
    /// Summarize the transcript that is already there, for example after a speaker was named.
    case summaryOnly
}

package struct RegenerateMeetingRequest: Codable, Equatable {
    package init(id: String, mode: MeetingRegeneration = .full) {
        self.id = id
        self.mode = mode
    }

    package var id: String
    package var mode: MeetingRegeneration = .full
}

/// An audio file to import as a meeting: a path on this Mac, or the file's bytes with its name. Exactly one of the two.
package struct ImportMeetingRequest: Codable, Equatable {
    package init(path: String? = nil, body: Data? = nil, fileName: String? = nil) {
        self.path = path
        self.body = body
        self.fileName = fileName
    }

    package var path: String?
    package var body: Data?
    /// The name the bytes had, which gives the format (`standup.m4a`). Needed with `body`.
    package var fileName: String?
}

package struct NameSpeakerRequest: Codable, Equatable {
    package init(speaker: Int, name: String) {
        self.speaker = speaker
        self.name = name
    }

    package var speaker: Int
    package var name: String
}

package struct DismissSpeakerRequest: Codable, Equatable {
    package init(speaker: Int, mixed: Bool = false) {
        self.speaker = speaker
        self.mixed = mixed
    }

    package var speaker: Int
    /// Two people share this voice, so it cannot be named.
    package var mixed = false
}

package struct MeetingStatus: Codable, Equatable {
    package init(
        phase: String,
        folder: String? = nil,
        appName: String,
        startedAt: Date? = nil,
        chunksDone: Int,
        chunksWaiting: Int,
        chunksFailed: Int,
        speakersToName: Int
    ) {
        self.phase = phase
        self.folder = folder
        self.appName = appName
        self.startedAt = startedAt
        self.chunksDone = chunksDone
        self.chunksWaiting = chunksWaiting
        self.chunksFailed = chunksFailed
        self.speakersToName = speakersToName
    }

    /// `idle`, `choosing`, `recording`, `finishing`, `summarizing` or `done`.
    package var phase: String
    package var folder: String?
    package var appName: String
    package var startedAt: Date?
    /// Chunks of the open recording that are transcribed, waiting and failed.
    package var chunksDone: Int
    package var chunksWaiting: Int
    package var chunksFailed: Int
    /// Voices of the last meeting that still need a name.
    package var speakersToName: Int
}

/// Meetings and their transcripts: list, summary and transcript text, regenerate, ask, delete, stop recording, name a speaker.
///
/// This is an `ObservableObject` so the transcripts page and the recording panel redraw as meetings change.
@MainActor
package final class MeetingsAPI {
    /// Fires before the recording, the library or a regeneration change.
    package let changes = ChangeSignal()
    private var recorder: MeetingRecorder
    /// False on a host with no audio capture, where the recording controls cannot work.
    package var recordingSupported: Bool { recorder.isSupported }
    private let library: MeetingLibrary
    private var forwarding: [ChangeToken] = []
    private var recorderForwarding: [ChangeToken] = []

    /// Opens the chat with these files attached. The app owner sets it.
    package var askHandler: (([URL]) -> Void)?

    /// The audio of the meetings on this Mac, as paired devices exchange it (sync step 7c).
    package let audio: MacMeetingAudio

    package init(recorder: MeetingRecorder, library: MeetingLibrary) {
        self.recorder = recorder
        self.library = library
        audio = MacMeetingAudio(root: library.root)
        // Chunks of a recording, and the marker of each accepted one, live next to the meetings folder and not in the temporary folder,
        // so a client that asks `complete` again after a restart or a reboot of the server still gets `accepted`.
        recordings = MeetingRecordingChunks(folder: library.root.deletingLastPathComponent().appendingPathComponent("meeting-recordings"))
        // Parts of an upload that never finished are of no use after two days.
        uploads.removeStale(olderThan: 2 * 86400)
        recordings.removeStale(olderThan: 2 * 86400)
        recorderForwarding = observe(recorder)
        forwarding = [
            library.changes.observe { [weak self] in self?.changes.send() },
            library.regenerator.changes.observe { [weak self] in
                self?.changes.send()
                self?.settleAfterChange()
            },
            library.importer.changes.observe { [weak self] in
                self?.changes.send()
                self?.settleAfterChange()
            },
        ]
    }

    private func observe(_ recorder: MeetingRecorder) -> [ChangeToken] {
        [recorder.changes.observe { [weak self] in
            self?.audio.activeFolder = self?.activeFolder
            self?.changes.send()
            self?.settleAfterChange()
        }]
    }

    // MARK: Compressed recordings

    /// The folders the clean-up must leave alone, as of the last change, for the thread it runs on.
    private final class CompactionBusy: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []
        private var everything = false

        func set(_ folders: [URL], everything: Bool) {
            lock.withLock {
                paths = Set(folders.map { $0.standardizedFileURL.path })
                self.everything = everything
            }
        }

        func contains(_ folder: URL) -> Bool { lock.withLock { everything || paths.contains(folder.standardizedFileURL.path) } }
    }

    private let compactionBusy = CompactionBusy()
    /// A processing job (`MeetingProcessingMac`, step 7e) is running. It writes decoded chunks into a meeting folder, so the clean-up
    /// waits. The API owner sets it around each pass, and the end of a pass starts the clean-up.
    package var isProcessing = false {
        didSet { if oldValue, !isProcessing { compactAudio() } }
    }
    private var compacting = false
    private var compactAgain = false
    private var lastActiveFolder: URL?
    private var lastCompleted = 0
    private var lastImporting = false

    /// Runs after a change has been applied (the signals fire before it): refreshes what the clean-up must skip, and starts it when a
    /// recording, a regeneration or an import has just ended.
    private func settleAfterChange() {
        Task { [weak self] in
            guard let self else { return }
            let active = activeFolder
            audio.activeFolder = active
            refreshCompactionBusy()
            let ended = (lastActiveFolder != nil && active == nil) || library.regenerator.completed != lastCompleted
                || (lastImporting && !library.importer.isImporting)
            lastActiveFolder = active
            lastCompleted = library.regenerator.completed
            lastImporting = library.importer.isImporting
            if ended { compactAudio() }
        }
    }

    private func refreshCompactionBusy() {
        let rebuilt = library.regenerator.activeID.map { library.root.appendingPathComponent($0) }
        compactionBusy.set([activeFolder, rebuilt].compactMap { $0 }, everything: library.importer.isImporting || isProcessing)
    }

    /// Replaces the WAV chunks of finished meetings with one compressed recording (`MeetingAudioCompaction`), in the background and one
    /// run at a time. A meeting that is being recorded, rebuilt or imported is left for the next run. Does nothing without an encoder.
    /// Called at launch, daily, after a sync, and when a recording, a regeneration or an import ends.
    @discardableResult
    package func compactAudio() -> Task<Void, Never>? {
        guard let encoder = audio.encoder else { return nil }
        guard !compacting else { compactAgain = true; return nil }
        compacting = true
        refreshCompactionBusy()
        let root = library.root, busy = compactionBusy, audio = audio
        return Task.detached(priority: .utility) { [weak self] in
            let done = MeetingAudioCompaction.run(root: root, encoder: encoder) { busy.contains($0) || audio.activeFolder?.standardizedFileURL.path == $0.standardizedFileURL.path }
            await self?.compactionFinished(deleted: !done.isEmpty)
        }
    }

    private func compactionFinished(deleted: Bool) {
        compacting = false
        if deleted { library.reload() }
        if compactAgain {
            compactAgain = false
            compactAudio()
        }
    }

    /// Replaces the recorder a host started with. The Mac server does it once, to put the Mac's recorder in place of the one that records nothing.
    package func attach(recorder replacement: MeetingRecorder, events: APIEventBus?) {
        replacement.events = events
        recorder = replacement
        recorderForwarding = observe(replacement)
        changes.send()
    }

    // MARK: Library

    /// The meetings for the transcripts page, newest first.
    package var meetings: [MeetingRecord] { library.meetings }

    /// False until the first background load has finished. The Transcripts page shows a loading state, not "no meetings", until then.
    package var isLoaded: Bool { library.isLoaded }

    /// True while the first load has not finished, so a screen shows that it is loading and not "no meetings".
    package var isLoading: Bool { !library.isLoaded }

    /// Starts a load in the background and returns at once.
    package func reload() { library.reload() }

    /// Returns when the list has been loaded at least once. A caller that answers with the list awaits it.
    package func loaded() async { await library.loaded() }

    /// Starts a load and returns when its result is in `meetings`.
    package func reloaded() async { await library.reloaded() }

    /// The regenerator, for the host to set the summary agent, the key, the diarizer and the voice store it uses. Only a host composition reads it.
    package var regenerator: MeetingRegenerator { library.regenerator }

    /// The importer of uploaded audio, for the host to set the transcoder it decodes with.
    package var importer: MeetingImporter { library.importer }

    /// The processing of synced audio on this Mac (step 7e), with the transcriber and summary agent Regenerate uses.
    package func processing(decode: @escaping @Sendable (URL) throws -> [Float]) -> MeetingProcessingMac {
        let audio = audio
        return MeetingProcessingMac(root: library.root, regenerator: library.regenerator,
                                    isActive: { audio.activeFolder?.standardizedFileURL.path == $0.standardizedFileURL.path }, decode: decode)
    }

    /// Writes the meetings other devices recorded into their folders, off the main thread, and reloads the list afterwards.
    package func applySynced() {
        SyncedMeetings.schedule(root: library.root) { [weak library] result in library?.syncedChanges(result) }
    }

    package func list() async -> [MeetingInfo] {
        await library.loaded()
        return infos()
    }

    /// The list as of the last load, without waiting for one.
    package func infos() -> [MeetingInfo] {
        library.loadIfNeeded()
        let active = activeFolder
        return library.meetings.map { meeting in
            MeetingInfo(id: meeting.id, date: meeting.date, preview: meeting.preview, hasSummary: meeting.hasSummary,
                        hasTranscript: meeting.hasTranscript, hasAudio: meeting.hasAudio, active: meeting.folder == active,
                        ref: ref(meeting),
                        room: meeting.isRoom ? true : nil, title: meeting.title, device: meeting.device)
        }
    }

    /// The ids of meetings are kept in the app's database. Set by the API owner once the database is open.
    package var records: RecordRefs? { didSet { library.records = records } }

    /// Where a meeting's audio stands for its screen. `waiting` names the device that recorded the meeting, whose audio has not synced yet.
    package enum AudioState: Equatable {
        case none
        case ready
        case waiting(device: String)
        /// The Keep recordings limit removed the audio from this device, or the meeting is older than the limit and its audio was never fetched.
        case removed
    }

    /// The change log the Keep recordings setting is kept in. Set by the API owner once the database is open.
    package var settingsDatabase: Database? { didSet { keepCache = nil } }

    /// How long this Mac keeps meeting audio, as the devices last chose it.
    package var keepRecordings: KeepRecordings {
        get {
            if let keepCache { return keepCache }
            guard let settingsDatabase else { return .default }
            let value = KeepRecordings.current(in: settingsDatabase)
            keepCache = value
            return value
        }
        set {
            guard let settingsDatabase else { return }
            KeepRecordings.set(newValue, in: settingsDatabase)
            keepCache = newValue
            removeExpiredAudio()
        }
    }

    /// The setting as last read, so a list of meetings reads it once and not once per meeting. `set` replaces it, and a sync that applied
    /// changes (`forgetKeepRecordings`) drops it, since another device may have chosen a new limit.
    private var keepCache: KeepRecordings?

    package func forgetKeepRecordings() { keepCache = nil }

    /// Reads the Keep recordings setting in the background when it is not in memory, so `audioState` on the main thread finds it there.
    package func loadKeepRecordings() async {
        guard keepCache == nil, let database = settingsDatabase else { return }
        let value = (try? await database.readInBackground { KeepRecordings.current($0) }) ?? .default
        if keepCache == nil, settingsDatabase === database { keepCache = value }
    }

    /// Deletes the audio of processed meetings older than the Keep recordings limit. Runs at launch, daily, after a sync and when the
    /// setting changes. Returns how many meetings lost their audio.
    @discardableResult
    package func removeExpiredAudio(now: Date = Date()) -> Int {
        let removed = MeetingAudioCleanup.run(audio, keep: keepRecordings, now: now)
        if !removed.isEmpty { library.reload() }
        compactAudio()
        return removed.count
    }

    package func audioState(_ meeting: MeetingRecord) -> AudioState {
        // A meeting this Mac recorded makes its compressed file from the chunks when it is first played.
        if meeting.hasCompressedAudio || (meeting.hasAudio && !meeting.recordedElsewhere) { return .ready }
        if meeting.audioRemoved { return .removed }
        // A meeting older than the limit does not fetch its audio, so the notice must not promise it.
        if meeting.recordedElsewhere, keepRecordings.expired(startedAt: meeting.date, now: Date()) { return .removed }
        return meeting.recordedElsewhere ? .waiting(device: meeting.device?.name ?? "the recording device") : .none
    }

    /// The compressed audio of a meeting, made from its recording first when this Mac recorded it. Runs off the main thread.
    package func audioFile(_ id: String) async throws -> URL {
        await library.loaded()
        let record = try record(id)
        guard let ref = ref(record), let file = try await audio.file(ref: ref) else { throw APIError.notFound("this meeting has no audio here") }
        library.reload()
        return file
    }

    /// The meeting's public `meeting_` id, for its detail page.
    package func ref(_ meeting: MeetingRecord) -> String? {
        meeting.ref ?? records.flatMap { MeetingIdentity.ref(folder: meeting.folder, records: $0) }
    }

    package func get(_ id: String) async throws -> MeetingInfo {
        await library.loaded()
        return try current(id)
    }

    /// One meeting of the list as last loaded, without waiting for a load.
    package func current(_ id: String) throws -> MeetingInfo {
        guard let info = infos().first(where: { $0.id == id }) else { throw APIError.notFound("no meeting with id \"\(id)\"") }
        return info
    }

    /// The summary or transcript text. Nil when the meeting has no such file yet. The read runs off the main thread.
    package func text(_ request: MeetingTextRequest) async throws -> String? {
        await library.loaded()
        let record = try record(request.id)
        let folder = record.folder
        let isSummary = request.kind == .summary
        return await Task.detached {
            isSummary ? MeetingStore.readSummary(folder) : MeetingStore.readTranscript(folder)
        }.value
    }

    // MARK: Notes

    /// Counts changes to notes, so an open editor reads them again.
    package var notesRevision: Int { library.notesRevision }

    /// The notes of a meeting, empty when it has none.
    package func notes(_ id: String) -> String {
        (try? record(id)).map { MeetingNotes.read($0.folder) } ?? ""
    }

    /// Saves what the user typed. Allowed while the meeting is recorded or rebuilt.
    package func saveNotes(_ id: String, _ text: String) throws {
        try writeNotes(text, in: record(id).folder)
    }

    /// The notes of the meeting being recorded, for the recording bubble.
    package var recordingNotes: String { recorder.folder.map(MeetingNotes.read) ?? "" }

    /// The meeting the recording bubble's notes belong to.
    package var recordingFolder: URL? { recorder.folder }

    /// `folder` is the recording the text was typed for, so a late keystroke cannot land in the next meeting.
    package func saveRecordingNotes(_ text: String, in folder: URL?) {
        guard let folder, folder == recorder.folder else { return }
        try? writeNotes(text, in: folder)
    }

    /// Adds a `[HH:mm:ss] text` line to the recording's notes. Blank text adds nothing, and neither does a folder that is no longer
    /// the recording's.
    package func addRecordingNote(_ text: String, in folder: URL?, at date: Date = Date()) {
        guard let folder, folder == recorder.folder, MeetingNotes.canSend(text) else { return }
        try? writeNotes(MeetingNotes.appending(text, at: date, to: MeetingNotes.read(folder)), in: folder)
    }

    private func writeNotes(_ text: String, in folder: URL) throws {
        do { try library.saveNotes(text, in: folder) } catch { throw APIError.failed("Could not save the notes: \(error.localizedDescription)") }
    }

    /// Moves the meeting's folder to the Trash. The meeting being recorded or rebuilt cannot be deleted.
    package func delete(_ id: String) async throws {
        await library.loaded()
        let record = try record(id)
        guard record.folder != activeFolder, regenerationID != id else { throw APIError.conflict("this meeting is still being recorded or rebuilt") }
        do { try await library.delete(id) } catch { throw APIError.failed("Could not move it to the Trash: \(error.localizedDescription)") }
    }

    /// Opens the chat with the meeting's transcript and summary attached.
    package func ask(_ id: String) throws {
        let files = try record(id).chatFiles
        guard !files.isEmpty else { throw APIError.invalid("this meeting has no transcript or summary yet") }
        guard let askHandler else { throw APIError.unavailable("the chat is not available") }
        askHandler(files)
    }

    // MARK: Suggested title and speaker names

    /// What the summary agent proposed for a room or imported meeting and the user has not accepted yet.
    package func suggestions(_ id: String) throws -> MeetingSuggestions {
        _ = try record(id)
        return library.suggestions(for: id)
    }

    /// Stores the title. An empty title clears it. The meeting being recorded or rebuilt is left alone.
    package func acceptTitle(_ id: String, title: String) throws {
        try checkEditable(id)
        do { try library.acceptTitle(id, title: title) } catch { throw Self.apiError(error) }
    }

    /// Names a voice in a saved meeting, and stores the voice the way naming a speaker after the meeting does.
    package func acceptSpeakerSuggestion(_ id: String, label: String, name: String) async throws {
        try checkEditable(id)
        do { try await library.acceptSpeaker(id, label: label, name: name) } catch { throw Self.apiError(error) }
    }

    package func dismissSuggestions(_ id: String) throws {
        try checkEditable(id)
        library.dismissSuggestions(id)
    }

    private func checkEditable(_ id: String) throws {
        let record = try record(id)
        guard record.folder != activeFolder, regenerationID != id else { throw APIError.conflict("this meeting is still being recorded or rebuilt") }
    }

    private static func apiError(_ error: Error) -> APIError {
        switch error as? MeetingLibrary.SuggestionError {
        case .noMeeting?: return .notFound("no such meeting")
        case .notSuggested?, .emptyName?: return .invalid((error as? LocalizedError)?.errorDescription ?? "invalid")
        default: return .failed("The files could not be updated.")
        }
    }

    // MARK: Regeneration

    package var regenerationID: String? { library.regenerator.activeID }
    package var regenerationProgress: RegenerationProgress? { library.regenerator.progress }
    package var regenerationErrors: [String: String] { library.regenerator.errors }
    /// Counts finished runs, so a view knows when the files on disk changed.
    package var regenerationsCompleted: Int { library.regenerator.completed }

    /// Why a meeting cannot be rebuilt now, or nil when it can.
    package func regenerationBlocked(_ id: String, mode: MeetingRegeneration = .full) -> String? {
        guard let record = try? record(id) else { return "No such meeting." }
        return library.regenerator.unavailableReason(for: record, activeFolder: activeFolder, requiresAudio: mode == .full)
    }

    /// Makes a new transcript and summary. The old files stay as `.prev.md`.
    package func regenerate(_ request: RegenerateMeetingRequest) async throws {
        await library.writesFinished()
        let record = try record(request.id)
        let ok = await library.regenerator.regenerate(record, mode: request.mode == .full ? .full : .summaryOnly, activeFolder: activeFolder)
        if !ok { throw APIError.failed(library.regenerator.errors[record.id] ?? "The meeting could not be rebuilt.") }
    }

    /// The launch sweep: finishes every meeting the app left unfinished (`MeetingUnfinished`), one after the other. A folder with a
    /// saved summary is left as it is, one with a complete transcript gets its summary only, and any other is transcribed again from its
    /// chunks. Each goes through the regenerator, as Regenerate does, so the result is logged and offered the same way. The marker is
    /// removed after each try, so a failed rebuild is not repeated at every launch: its reason is in `regenerationErrors`.
    package func finishUnfinished() async {
        let root = library.root
        let folders = await Task.detached { MeetingUnfinished.markedFolders(in: root) }.value
        for folder in folders {
            await library.writesFinished()
            guard folder.standardizedFileURL.path != activeFolder?.standardizedFileURL.path else { continue }
            let found = await Task.detached { () -> (MeetingRecord, MeetingUnfinished.Work)? in
                guard let work = MeetingUnfinished.work(for: folder), let record = MeetingLibrary.record(folder) else { return nil }
                return (record, work)
            }.value
            // A summary-only rebuild sends the transcript to the agent, so it follows the automatic summary setting.
            if let (record, work) = found, work == .full || library.regenerator.meetingConfig().autoSummary {
                // One rebuild at a time. No await between this wait and the call, so a Regenerate cannot start in between.
                while library.regenerator.activeID != nil { try? await Task.sleep(for: .milliseconds(500)) }
                await library.regenerator.regenerate(record, mode: work == .full ? .full : .summaryOnly, activeFolder: activeFolder)
            }
            await Task.detached { MeetingUnfinished.clear(folder) }.value
        }
    }

    // MARK: Import

    /// The file extensions an import accepts.
    package var importExtensions: [String] { MeetingImporter.extensions }
    package var isImporting: Bool { library.importer.isImporting }
    /// What the import is doing before the transcript starts, such as "Reading audio".
    package var importStage: String? { library.importer.stage }
    /// Why the last import failed, until the next one starts.
    package var importError: String? { library.importer.lastError }
    private var importTask: Task<Void, Never>?

    /// Imports an audio file as a meeting, the same import the Import button runs. Returns when the transcript and
    /// summary are written. An unsupported or too large file throws `invalid` and creates no meeting.
    @discardableResult
    package func importAudio(_ request: ImportMeetingRequest) async throws -> MeetingInfo {
        let record: MeetingRecord
        do {
            switch (request.path, request.body) {
            case (let path?, nil):
                let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                record = try await library.importer.importAudio(file: file)
            case (nil, let body?):
                let name = (request.fileName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw APIError.invalid("fileName is needed with body, for example \"standup.m4a\"") }
                // The bytes have no creation date of their own, so the meeting is dated when they arrive.
                let (folder, file) = try await Task.detached { try MeetingImportFile.write(body, named: name) }.value
                do {
                    record = try await library.importer.importAudio(file: file, date: library.importer.now())
                } catch {
                    await MeetingImportFile.remove(folder)
                    throw error
                }
                await MeetingImportFile.remove(folder)
            default:
                throw APIError.invalid("give either path or body, not both and not neither")
            }
        } catch let error as MeetingImportError {
            throw APIError.invalid(error.message)
        }
        return try await get(record.id)
    }

    // MARK: Upload from the phone

    /// Where parts of an upload wait until the file is whole. The app owner points it at a folder of its own.
    package var uploads = MeetingUploads(folder: FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-uploads"))

    /// Uploads whose import started. A phone that lost the answer to `complete` asks again, and must neither import the file twice nor
    /// send it again.
    private var completedUploads: [String: (size: Int64, task: Task<Void, Never>)] = [:]

    package func beginUpload(id: String, fileName: String, size: Int64) throws -> RemoteUploadStatus {
        if let done = completedUploads[id.uppercased()], done.size == size { return RemoteUploadStatus(id: id.uppercased(), size: size, received: size) }
        return try uploadCall { try uploads.begin(id: id, fileName: fileName, size: size) }
    }

    package func uploadStatus(id: String) throws -> RemoteUploadStatus { try uploadCall { try uploads.status(id: id) } }

    package func appendUpload(id: String, offset: Int64, data: Data) throws -> RemoteUploadStatus {
        try uploadCall { try uploads.append(id: id, offset: offset, data: data) }
    }

    /// Checks the whole file with the checks of the Mac's own import, then imports it in the background, after any import that is
    /// running. Returning means the Mac holds every byte, which is when the phone may delete its copy. A refused file is deleted here.
    /// Returns the task that ends when the import is done.
    @discardableResult
    package func completeUpload(id: String) throws -> Task<Void, Never> {
        if let done = completedUploads[id.uppercased()] { return done.task }
        let file = try uploadCall { try uploads.completed(id: id) }
        do {
            try library.importer.validate(file)
        } catch let error as MeetingImportError {
            uploads.discard(id: id)
            throw APIError.invalid(error.message)
        }
        let previous = importTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            _ = try? await self.library.importer.importAudio(file: file, date: self.library.importer.now())
            self.uploads.discard(id: id)
        }
        importTask = task
        completedUploads[id.uppercased()] = (try uploadCall { try uploads.status(id: id).size }, task)
        return task
    }

    // MARK: Room recording from the phone

    /// Where chunks of a recording from the phone wait until the recording is complete. The app owner points it at a folder of its own.
    package var recordings = MeetingRecordingChunks(folder: FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-recordings"))

    /// Recordings whose import started, so a phone that lost the answer to `complete` can ask again without a second meeting. After a
    /// restart of the server `recordings.accepted(id:)` answers the same.
    private var completedRecordings: [String: Task<Void, Never>] = [:]

    /// Keeps one chunk of `track`. Returning means the Mac holds it, which is when the sender may delete its copy.
    package func storeChunk(id: String, index: Int, data: Data, track: MeetingTrack = .room) throws {
        if completedRecordings[id.uppercased()] != nil { return }
        try recordingCall { try recordings.store(id: id, index: index, wav: data, track: track) }
    }

    /// Checks that chunks `0..<count` are all here, then builds the meeting from them in the background, after any import that is
    /// running. The chunks are deleted once the meeting folder holds the audio. Returns the task that ends when the import is done.
    @discardableResult
    package func completeRecording(id: String, count: Int, startedAt: Date) throws -> Task<Void, Never> {
        try completeRecording(id: id, counts: [.room: count], startedAt: startedAt, app: nil)
    }

    /// `counts` has one entry per track the recording has. A computer with the desktop app sends `.me` and `.them` and the name of the
    /// app it recorded. The answer is the same when the recording was accepted before, even before a restart of the server.
    @discardableResult
    package func completeRecording(id: String, counts: [MeetingTrack: Int], startedAt: Date, app: String?, speakerTimeline: SpeakerTimeline? = nil) throws -> Task<Void, Never> {
        if let done = completedRecordings[id.uppercased()] { return done }
        if recordings.accepted(id: id) != nil { return Task {} }
        guard !counts.isEmpty else { throw APIError.invalid("count or counts is needed") }
        guard counts.keys.contains(.room) == (counts.count == 1) else { throw APIError.invalid("a recording has the room track alone, or the me and them tracks") }
        var tracks: [MeetingTrack: [URL]] = [:]
        for (track, count) in counts { tracks[track] = try recordingCall { try recordings.files(id: id, count: count, track: track) } }
        let name = Self.cleanAppName(app)
        let previous = importTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            // The sender deleted its copy when it got the answer to `complete`, so the chunks stay here when the import fails. They are
            // removed after 2 days like any recording that did not finish.
            let imported = counts.keys.contains(.room)
                ? try? await self.library.importer.importRecording(chunks: tracks[.room] ?? [], date: startedAt)
                : try? await self.library.importer.importRecording(tracks: tracks, date: startedAt, appName: name ?? "unknown app", speakerTimeline: speakerTimeline)
            if imported != nil {
                // The marker is written once the meeting exists. When the server stops during the import, a repeated `complete` finds the
                // chunks and imports again.
                self.recordings.markAccepted(id: id, .init(startedAt: startedAt, counts: Dictionary(uniqueKeysWithValues: counts.map { ($0.key.filePrefix, $0.value) }), app: name))
                self.recordings.discard(id: id)
            }
        }
        importTask = task
        completedRecordings[id.uppercased()] = task
        return task
    }

    /// The app's name as the transcript header prints it between parentheses: one line, no parentheses, at most 60 characters.
    nonisolated static func cleanAppName(_ text: String?) -> String? {
        let cleaned = (text ?? "").unicodeScalars.filter { !CharacterSet.newlines.contains($0) && $0 != "(" && $0 != ")" }
        let name = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : String(name.prefix(60))
    }

    private func recordingCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as MeetingRecordingChunks.Failure {
            switch failure {
            case .invalid(let message): throw APIError.invalid(message)
            case .missing(let indexes): throw APIError.conflict("the Mac is missing chunks \(indexes.prefix(20).map(String.init).joined(separator: ", "))")
            }
        }
    }

    private func uploadCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as MeetingUploads.Failure {
            switch failure {
            case .invalid(let message): throw APIError.invalid(message)
            case .notFound: throw APIError.notFound("no upload with that id")
            case .offset(let held): throw APIError.conflict("the Mac holds \(held) bytes of this upload")
            }
        }
    }

    /// Starts importing each file one after the other, for a drop on the list and for Open With. Returns the task, which
    /// ends when the last one is done, or nil when there is nothing to import. A file that is refused sets `importError`.
    @discardableResult
    package func startImport(of urls: [URL]) -> Task<Void, Never>? {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return nil }
        let previous = importTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            for file in files {
                guard let self else { return }
                _ = try? await self.library.importer.importAudio(file: file)
            }
        }
        importTask = task
        return task
    }

    // MARK: Recording

    package var status: MeetingStatus {
        let counts = recorder.counts
        return MeetingStatus(phase: recorder.phase.rawValue, folder: recorder.folder?.path, appName: recorder.appName,
                             startedAt: recorder.startedAt, chunksDone: counts.done, chunksWaiting: counts.waiting,
                             chunksFailed: counts.failed, speakersToName: recorder.speakersToName.count)
    }

    /// The folder of the meeting being recorded or summarized, if any.
    package var activeFolder: URL? {
        [.recording, .finishing, .summarizing].contains(recorder.phase) ? recorder.folder : nil
    }

    /// Ends the recording. The transcript and summary follow.
    package func stopRecording() throws {
        guard recorder.isRecording else { throw APIError.conflict("no meeting is being recorded") }
        do { try recorder.stop() } catch { throw APIError.unavailable(error.localizedDescription) }
    }

    // MARK: Speakers

    package func nameSpeaker(_ request: NameSpeakerRequest) throws {
        guard recorder.speakersToName.contains(where: { $0.id == request.speaker }) || recorder.speakerTable.speaker(request.speaker) != nil else {
            throw APIError.notFound("no speaker \(request.speaker) in the last meeting")
        }
        guard !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw APIError.invalid("the name is empty") }
        recorder.nameSpeaker(request.speaker, as: request.name)
    }

    package func dismissSpeaker(_ request: DismissSpeakerRequest) throws {
        guard recorder.speakerTable.speaker(request.speaker) != nil else { throw APIError.notFound("no speaker \(request.speaker) in the last meeting") }
        recorder.dismissSpeaker(request.speaker, mixed: request.mixed)
    }

    // MARK: Stored voices

    /// The voices ironpet recognises in later meetings, each with how much speech it holds.
    package func voiceprints() -> [StoredVoice] { recorder.voiceStore.voices() }

    /// Whether the encrypted voice file exists, even when it holds no voice ironpet can read.
    package var hasVoiceFile: Bool { recorder.voiceStore.hasFile }

    /// True while the voice file exists but its key is not loaded (a Keychain dialog is pending or was denied). Reading `voiceprints()` asks again.
    package var voicesLocked: Bool { recorder.voiceStore.isLocked }

    package func forgetVoice(_ id: String) throws {
        guard recorder.voiceStore.voices().contains(where: { $0.id == id }) else { throw APIError.notFound("no stored voice with id \"\(id)\"") }
        recorder.voiceStore.forget(id: id)
    }

    /// Renames a stored voice and the speaker in its past meetings. The voiceprint itself does not change.
    /// Throws `invalid` for an empty name or a name another stored voice has, and changes nothing then.
    package func renameVoice(_ id: String, to name: String) async throws {
        let old: String
        do {
            old = try recorder.voiceStore.rename(id: id, to: name)
        } catch let error as VoiceStore.RenameError {
            switch error {
            case .emptyName: throw APIError.invalid("Type a name.")
            case .nameTaken: throw APIError.invalid("Another voice already has that name.")
            case .notFound: throw APIError.notFound("no stored voice with id \"\(id)\"")
            case .unavailable: throw APIError.unavailable("The voice file cannot be read or written.")
            }
        }
        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard old != new else { return }
        let outcome = await library.renameSpeaker(from: old, to: new, skipping: activeFolder.map { [$0] } ?? [])
        if outcome.failed > 0 {
            throw APIError.failed("The voice was renamed, but \(outcome.failed) past meeting(s) could not be updated.")
        }
    }

    package func forgetAllVoices() { recorder.voiceStore.forgetAll() }

    /// How many stored voices of this embedding model this computer cannot read because their key stayed on another computer.
    package var unreadableVoices: Int { recorder.voiceStore.unreadableCount }

    /// The voice key as text for "Copy voice key". Nil while the key is not loaded. The caller puts it on a clipboard and never logs it.
    package func voiceKeyText() -> String? { recorder.voiceStore.exportKey() }

    /// "Enter voice key": opens the voices of another computer with its key.
    package func enterVoiceKey(_ text: String) -> VoiceStore.EnterKeyResult { recorder.voiceStore.enterKey(text) }

    // MARK: The recording panel

    package var phase: MeetingPhase { recorder.phase }
    package var isStarting: Bool { recorder.isStarting }
    package var apps: [AudioApp] { recorder.apps }
    package var choice: AudioChoice { get { recorder.choice } set { recorder.choice = newValue } }
    package var notice: String? { recorder.notice }
    package var appName: String { recorder.appName }
    /// The open meeting records the microphone alone.
    package var isRoom: Bool { recorder.isRoom }
    package var startedAt: Date? { recorder.startedAt }
    /// The name of the folder the open meeting is saved in.
    package var folderLabel: String { recorder.folder?.lastPathComponent ?? "" }
    package var myLevels: LevelBuffer { recorder.myLevels }
    package var theirLevels: LevelBuffer { recorder.theirLevels }
    package var counts: (done: Int, waiting: Int, failed: Int) { recorder.counts }
    package var recentLines: [MeetingLine] { recorder.recentLines }
    package var lines: [MeetingLine] { recorder.lines }
    package var summaryState: MeetingSummaryState { recorder.summary }
    /// Starts a recording of `app` (a bundle id, or `room` for the microphone alone), or of the source the last meeting used. It answers
    /// when the start was accepted; a permission that is refused shows later in `notice`.
    package func startRecording(app: String?) throws {
        guard recorder.isSupported else { throw APIError.unavailable("this computer cannot record a meeting") }
        guard [.idle, .done].contains(recorder.phase) else { throw APIError.conflict("a meeting is already being recorded") }
        recorder.showPicker()
        guard recorder.phase == .choosing else { throw APIError.unavailable("meeting transcripts are off in Settings") }
        if let app, !app.isEmpty {
            if app == "room" {
                recorder.choice = .room
            } else if let found = recorder.apps.first(where: { $0.bundleID == app }) {
                recorder.choice = .app(found)
            } else {
                recorder.dismiss()
                throw APIError.invalid("no running app \"\(app)\" to record")
            }
        }
        do { try recorder.start() } catch { throw APIError.unavailable(error.localizedDescription) }
    }

    /// Who the call app shows as speaking, while a call records.
    package var currentSpeaker: String? { recorder.currentSpeaker }

    /// The newest loudness of each track, for the pill: `Me` and `Them`, or `Room` for a microphone-only meeting.
    package var trackLevels: [(name: String, level: Float)] {
        func level(_ buffer: LevelBuffer) -> Float { buffer.recent(1).bars.last ?? 0 }
        return recorder.isRoom ? [("Room", level(recorder.myLevels))] : [("Me", level(recorder.myLevels)), ("Them", level(recorder.theirLevels))]
    }

    /// Starts a recording. Where nothing can record, it does nothing.
    package func start() { try? recorder.start() }
    package func dismiss() { recorder.dismiss() }
    package func confirmDiscard() { recorder.confirmDiscard() }
    package func confirmEnd() { recorder.confirmEnd() }
    package func retryFailed() { recorder.retryFailed() }
    package func openTranscript() { recorder.openTranscript() }
    package func openSummary() { recorder.openSummary() }
    package func openInChat() { recorder.openInChat() }
    /// Opens Settings on the Meetings page, where voices are named.
    package func labelSpeakers() { recorder.onLabelSpeakers?() }

    // Naming the voices of the last meeting.
    package var hasSpeakersToName: Bool { recorder.hasSpeakersToName }
    package var speakersToName: [MeetingSpeaker] { recorder.speakersToName }
    package var storedNames: [String] { recorder.storedNames }
    package func knownNames(stored: [String]) -> [String] { recorder.knownNames(stored: stored) }
    package func sampleLine(for id: Int) -> String? { recorder.sampleLine(for: id) }
    package var canRegenerateSummary: Bool { recorder.canRegenerateSummary }
    package var regeneratingSummary: Bool { recorder.regeneratingSummary }
    package func regenerateSummary() { recorder.regenerateSummary() }

    private func record(_ id: String) throws -> MeetingRecord {
        library.loadIfNeeded()
        guard let record = library.meetings.first(where: { $0.id == id }) else { throw APIError.notFound("no meeting with id \"\(id)\"") }
        return record
    }
}

#if canImport(Combine)

extension MeetingsAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
