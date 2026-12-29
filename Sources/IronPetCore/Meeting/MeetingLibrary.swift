import Foundation
#if canImport(Combine)
import Combine
#endif
import IronPetKit

/// A past (or running) meeting: one folder under `~/.ironpet/meetings`.
package struct MeetingRecord: Identifiable, Equatable {
    package init(folder: URL, date: Date, preview: String, hasSummary: Bool, hasTranscript: Bool, hasAudio: Bool = false, isRoom: Bool = false, title: String? = nil,
                     hasCompressedAudio: Bool = false, recordedElsewhere: Bool = false, audioRemoved: Bool = false, hasChatFiles: Bool = false) {
        self.hasChatFiles = hasChatFiles
        self.audioRemoved = audioRemoved
        self.hasCompressedAudio = hasCompressedAudio
        self.recordedElsewhere = recordedElsewhere
        self.folder = folder
        self.date = date
        self.preview = preview
        self.hasSummary = hasSummary
        self.hasTranscript = hasTranscript
        self.hasAudio = hasAudio
        self.isRoom = isRoom
        self.title = title
    }

    package let folder: URL
    package let date: Date
    /// The first line of the summary that is not a heading, or of the transcript when there is no summary yet.
    package let preview: String
    package let hasSummary: Bool
    package let hasTranscript: Bool
    /// The meeting can be transcribed again: the folder has WAV chunks, or it has the compressed recording (`audio.m4a`) and this device
    /// recorded the meeting, which is all the clean-up keeps of a finished one.
    package var hasAudio = false
    /// Recorded in a room: the microphone alone, with the voices told apart by speaker recognition.
    package var isRoom = false
    /// The title the user accepted or typed, from `title.txt`. Nil until then.
    package var title: String? = nil
    /// The device that recorded the meeting. Nil until the library reads the devices, and in a library with no change log.
    package var device: ChatDeviceLabel? = nil
    /// The folder holds the compressed audio (`audio.m4a`), made here or received from the device that recorded the meeting.
    package var hasCompressedAudio = false
    /// Another device recorded the meeting, so its audio comes from that device and may not have arrived yet.
    package var recordedElsewhere = false
    /// The Keep recordings limit deleted this device's audio of the meeting. The transcript and summary stay.
    package var audioRemoved = false
    /// The folder has `transcript.md` or `summary.md`, so "Ask Ghost" has something to attach. Read with the folder's listing, so a
    /// row does not look at the disk again.
    package var hasChatFiles = false
    /// The meeting's public `meeting_` id, assigned by the load. Nil in a library with no `records`.
    package var ref: String? = nil

    /// This device recorded the meeting and holds its compressed recording, which Transcribe again decodes.
    var canTranscribeFromFile: Bool { hasCompressedAudio && !recordedElsewhere }

    package var audioURL: URL { folder.appendingPathComponent(MacMeetingAudio.fileName) }
    package var id: String { folder.lastPathComponent }
    package var transcriptURL: URL { folder.appendingPathComponent("transcript.md") }
    package var summaryURL: URL { folder.appendingPathComponent("summary.md") }
    /// What "Ask Ghost about this meeting" attaches, the same files the meeting bubble sends.
    package var chatFiles: [URL] { [transcriptURL, summaryURL].filter { FileManager.default.fileExists(atPath: $0.path) } }
}

/// The Transcripts section's list. `meetings` is a snapshot that a background load fills (`MeetingDisk`), so no caller reads the
/// database or the folders on the main thread. Writes change the snapshot at once and run their file and database work, in call
/// order, on one serial queue (`jobs`). A load waits for the jobs queued before it.
@MainActor
package final class MeetingLibrary {
    /// Fires when `meetings` changes.
    package let changes = ChangeSignal()
    private let snapshot = LoadedSnapshot(initial: MeetingList())
    /// What `events` was last told about.
    private var published: [MeetingRecord] = []
    /// Callers waiting for a number of applied loads (`loaded`, `reloaded`).
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var started = false
    /// The file and database work of the writes, one after the other. Its jobs run in call order and finish before a quit.
    private let jobs = BackgroundFiles()
    package var meetings: [MeetingRecord] { snapshot.value.records }
    /// Counts changes to any meeting's notes, here or from another device, so an open editor reads them again.
    package private(set) var notesRevision = 0 { willSet { changes.send() } }
    /// The logging of typed notes waits this long after the last keystroke. The file is written at once.
    private var pendingNoteLogs: [URL: Task<Void, Never>] = [:]
    /// Where `meetings.changed` is published for API clients.
    package weak var events: APIEventBus?
    /// Rebuilds a meeting's transcript and summary. Lives here so the list and the work on it share one place.
    package let regenerator = MeetingRegenerator()
    /// Called with the folder after a meeting went to the Trash, so its text leaves the memory index.
    package var onDeleted: ((URL) -> Void)?
    /// Called after a speaker was named or renamed in a saved meeting, with the speaker's name and the meeting's folder.
    package var onSpeakerNamed: ((_ name: String, _ folder: URL) -> Void)?
    /// A summary another device made was written into a meeting's folder. The app hands it to the inbox scan, which only the job host runs.
    package var onSyncedSummary: ((URL, String) -> Void)?
    package let root: URL
    /// Gives each meeting its public id during the load, so a reply never reads or writes the database for it. The API owner sets it.
    package var records: RecordRefs?
    /// Names the device that recorded each meeting, by meeting id (the folder's name). Nil reads the recorders from the change log and the
    /// names from the devices. A preview or a test sets its own. It runs off the main thread.
    package var deviceLabels: (@Sendable ([MeetingRecord]) -> [String: ChatDeviceLabel])?
    /// The meetings (by id) that another device recorded. Nil reads the recorders from the change log. A preview or a test sets its own.
    /// It runs off the main thread.
    package var elsewhereIDs: (@Sendable ([MeetingRecord]) -> Set<String>)?
    /// Turns an audio file into a meeting in this library.
    package lazy var importer = MeetingImporter(library: self, root: root)

    package init(root: URL = Paths.meetings) {
        self.root = root
        snapshot.onChange = { [weak self] in self?.snapshotChanged() }
    }

    /// The folder for a meeting that began at `date`: `yyyy-MM-dd-HHmm`, with `-2`, `-3` … when that minute is taken.
    package nonisolated static func newFolder(for date: Date, in root: URL) -> URL {
        let base = MeetingTranscript.folderName(date)
        var url = root.appendingPathComponent(base)
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(base)-\(suffix)")
            suffix += 1
        }
        return url
    }

    /// True once a load has finished. Until then `meetings` is empty because nobody has read the folder yet, not because there are none.
    package var isLoaded: Bool { snapshot.isLoaded }

    private func snapshotChanged() {
        changes.send()
        let ready = waiters.filter { $0.target <= snapshot.reloadsApplied }
        waiters.removeAll { $0.target <= snapshot.reloadsApplied }
        for waiter in ready { waiter.continuation.resume() }
        if snapshot.value.records != published {
            published = snapshot.value.records
            events?.publish(.meetingsChanged)
        }
    }

    private func wait(untilApplied target: Int) async {
        guard snapshot.reloadsApplied < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }

    /// Returns when the writes made before this call (a title, a speaker name, a delete) are in the database and the folders. A caller
    /// that reads them back from disk, such as a rebuild of the meeting, waits for this first.
    package func writesFinished() async {
        await jobs.pendingWritesFinished()
    }

    /// Starts the first load the first time a caller needs the list, such as the Transcripts page opening. It returns at once.
    package func loadIfNeeded() {
        if !started { reload() }
    }

    /// Returns when the list has been loaded at least once. A caller that must not answer "no meetings" before the first load, such as
    /// the phone's `GET /v1/meetings` right after the app starts, awaits this.
    package func loaded() async {
        loadIfNeeded()
        await wait(untilApplied: 1)
    }

    /// Starts a load and returns when its result is in `meetings`.
    package func reloaded() async {
        let target = snapshot.reloadsApplied + 1
        reload()
        await wait(untilApplied: target)
    }

    /// Reads the folder and the database in the background and replaces `meetings` when that is done. It returns at once. The latest
    /// call wins, and a load never overwrites a change made after it began.
    package func reload() {
        started = true
        let (disk, load) = loader()
        snapshot.reload { await load(disk) }
        // A reload follows a summary, a rename or a regenerate, so the change log catches up here, off the main thread. The end of a
        // recording schedules its own catch-up.
        SyncFiles.shared?.scheduleMeetings(root)
    }

    /// Reads the list on the calling thread. For a preview, which renders at once and has no run loop to wait for.
    package func loadNow() {
        started = true
        let (disk, _) = loader()
        let labels = deviceLabels, elsewhere = elsewhereIDs
        snapshot.applyLoaded(disk.load(recorders: nil, records: records, labels: labels, elsewhere: elsewhere))
    }

    private func loader() -> (MeetingDisk, @Sendable (MeetingDisk) async -> MeetingList) {
        let disk = MeetingDisk(root: root, database: MeetingStore.database)
        let labels = deviceLabels, elsewhere = elsewhereIDs
        let log = SyncFiles.shared, devices = ChatDevices.shared, jobs = jobs, records = records
        return (disk, { disk in
            await jobs.pendingWritesFinished()
            if let database = disk.database { await database.pendingWritesFinished() }
            var recorders: MeetingDisk.Recorders?
            if let log, labels == nil || elsewhere == nil {
                recorders = MeetingDisk.Recorders(byRef: log.meetingRecorders(), node: log.nodeID,
                                                  devices: labels == nil ? await devices?.currentInBackground() : nil)
            }
            return disk.load(recorders: recorders, records: records, labels: labels, elsewhere: elsewhere)
        })
    }

    private func disk() -> MeetingDisk { MeetingDisk(root: root, database: MeetingStore.database) }

    /// Runs `work` after the writes queued before it, then lets the change log catch up with what it wrote.
    private func enqueue(_ work: @escaping @Sendable () -> Void) {
        let root = root
        jobs.run {
            work()
            SyncFiles.shared?.scheduleMeetings(root)
        }
    }

    private func perform<T>(_ work: @escaping @Sendable () -> T) async -> T {
        let root = root
        return await withCheckedContinuation { continuation in
            jobs.run {
                let result = work()
                SyncFiles.shared?.scheduleMeetings(root)
                continuation.resume(returning: result)
            }
        }
    }

    /// Meetings of other devices were written or removed on disk (`SyncedMeetings`). A removed folder leaves the memory index, as a
    /// meeting deleted here does.
    package func syncedChanges(_ result: SyncedMeetings.Result) {
        for folder in result.removed { onDeleted?(folder) }
        for summary in result.summaries { onSyncedSummary?(summary.folder, summary.text) }
        notesRevision += 1
        reload()
    }

    /// Saves typed notes to the meeting's `notes.md`, and logs them for sync once typing pauses. A quit before that leaves the file,
    /// which the next launch logs.
    package func saveNotes(_ text: String, in folder: URL) throws {
        guard try MeetingNotes.save(text, in: folder) else { return }
        notesRevision += 1
        pendingNoteLogs[folder]?.cancel()
        pendingNoteLogs[folder] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            SyncFiles.shared?.scheduleMeeting(folder)
            self?.pendingNoteLogs[folder] = nil
        }
    }

    /// Writes `new` over `old` in the saved meetings that have a line from that speaker. The caller names the folder
    /// being recorded, which the recorder still writes itself. Returns when the files are written.
    package func renameSpeaker(from old: String, to new: String, skipping: Set<URL> = []) async -> SpeakerRename.Outcome {
        let root = root
        let (outcome, updated) = await perform { () -> (SpeakerRename.Outcome, [URL]) in
            var updated: [URL] = []
            let outcome = SpeakerRename.apply(root: root, from: old, to: new, skipping: skipping) { updated.append($0) }
            return (outcome, updated)
        }
        reload()
        for folder in updated { onSpeakerNamed?(new, folder) }
        return outcome
    }

    // MARK: Suggestions

    package enum SuggestionError: LocalizedError, Equatable {
        case noMeeting, notSuggested, emptyName, failed
        package var errorDescription: String? {
            switch self {
            case .noMeeting: return "No such meeting."
            case .notSuggested: return "This meeting has no such speaker."
            case .emptyName: return "Type a name."
            case .failed: return "The files could not be updated."
            }
        }
    }

    /// The title and speaker names proposed for a meeting and not yet accepted.
    package func suggestions(for id: String) -> MeetingSuggestions {
        snapshot.value.suggestions[id] ?? MeetingSuggestions()
    }

    /// Stores the title the user accepted or edited. An empty title clears it. The suggested title is used up. The list shows the title
    /// at once, and the database and the change log follow in order.
    package func acceptTitle(_ id: String, title: String) throws {
        guard let meeting = meetings.first(where: { $0.id == id }) else { throw SuggestionError.noMeeting }
        let cleaned = MeetingSuggestions.cleanedTitle(title)
        snapshot.change { list in
            if let index = list.records.firstIndex(where: { $0.id == id }) { list.records[index].title = cleaned }
            list.suggestions[id]?.title = nil
            if list.suggestions[id]?.isEmpty == true { list.suggestions[id] = nil }
        }
        let folder = meeting.folder, disk = disk()
        enqueue { [weak self] in
            guard !disk.acceptTitle(title, in: folder) else { return }
            NSLog("ironpet: could not store the title of \(folder.lastPathComponent)")
            // The list showed the title at once, so a failed write loads the stored state again.
            Task { @MainActor in self?.reload() }
        }
    }

    /// Names a voice of a saved meeting the way naming it right after the meeting does: every line and the summary show
    /// the name, and the voice goes into the voice store when it has enough speech and speaker recognition is on.
    /// Returns when the files are written, since a name the transcript does not have is refused.
    package func acceptSpeaker(_ id: String, label: String, name: String) async throws {
        guard let meeting = meetings.first(where: { $0.id == id }) else { throw SuggestionError.noMeeting }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SuggestionError.emptyName }
        let folder = meeting.folder, disk = disk()
        switch await perform({ disk.acceptSpeaker(label: label, name: name, in: folder) }) {
        case .notSuggested: throw SuggestionError.notSuggested
        case .failed: throw SuggestionError.failed
        case .renamed: break
        }
        if let voice = regenerator.speakerVoices[id]?[label] {
            if regenerator.recogniseSpeakers(), !voice.mixed {
                _ = regenerator.voiceStore.enroll(name: name, embedding: voice.centroid, seconds: voice.seconds, meetingConfirmed: true)
            }
            regenerator.speakerVoices[id]?[label] = nil
        }
        snapshot.change { list in
            list.suggestions[id]?.speakers[label] = nil
            if list.suggestions[id]?.isEmpty == true { list.suggestions[id] = nil }
        }
        reload()
        onSpeakerNamed?(name, folder)
    }

    /// Drops what was proposed for a meeting, for "No thanks".
    package func dismissSuggestions(_ id: String) {
        guard let meeting = meetings.first(where: { $0.id == id }) else { return }
        snapshot.change { $0.suggestions[id] = nil }
        regenerator.speakerVoices[id] = nil
        let folder = meeting.folder, disk = disk()
        enqueue { disk.dismiss(in: folder) }
    }

    /// Moves the folder to the Trash rather than deleting it, so a wrong click can be undone in Finder. The list drops the meeting at
    /// once. When the move fails, the list loads again and has it back.
    package func delete(_ id: String) async throws {
        guard let meeting = meetings.first(where: { $0.id == id }) else { return }
        snapshot.change { list in
            list.records.removeAll { $0.id == id }
            list.suggestions[id] = nil
        }
        let folder = meeting.folder, disk = disk()
        let result = await perform { () -> Result<Void, Error> in Result { try disk.delete(id: id, folder: folder) } }
        if case .failure(let error) = result {
            reload()
            throw error
        }
        onDeleted?(folder)
    }

    /// One meeting read from the database or its folder on the calling thread, for a caller that is already off the main thread or
    /// needs a single meeting. The list itself loads in the background.
    package nonisolated static func record(_ folder: URL) -> MeetingRecord? {
        MeetingDisk.record(folder)
    }

    /// `yyyy-MM-dd-HHmm`, with the `-2`, `-3` … suffix a second meeting in the same minute gets.
    package nonisolated static func date(folderName: String) -> Date? {
        let parts = folderName.split(separator: "-")
        guard parts.count == 4 || parts.count == 5, parts.dropFirst(4).allSatisfy({ Int($0) != nil }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.date(from: parts.prefix(4).joined(separator: "-"))
    }

    package nonisolated static func firstLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") && $0 != "---" }
            .map { line in
                var line = line
                for marker in ["- ", "* ", "> "] where line.hasPrefix(marker) { line.removeFirst(marker.count) }
                return line.replacingOccurrences(of: "**", with: "")
            }
    }
}

#if canImport(Combine)

extension MeetingLibrary: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
