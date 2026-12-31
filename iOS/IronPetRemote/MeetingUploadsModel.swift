import Foundation
import IronPetKit
import Observation

/// The audio files that wait on the phone for the Mac, and the work of sending them. The files are in the app group folder, which is
/// where the share extension puts them too, so a file shared while the app is closed is found here on the next launch.
@MainActor @Observable
final class MeetingUploadsModel {
    private(set) var pending: [PendingUpload] = []
    /// A line about a file that was not queued, such as the Mac's refusal text.
    var message: String?
    private(set) var sending = false

    @ObservationIgnored let queue: MeetingUploadQueue
    @ObservationIgnored private let transport: any MeetingUploadTransport
    /// Recordings made on the phone. Their chunks go out while the recording runs and when the Mac comes back.
    @ObservationIgnored let recordings: MeetingRecordingQueue?
    @ObservationIgnored private let recordingTransport: (any MeetingRecordingTransport)?
    @ObservationIgnored private let retryDelay: Duration
    /// Copies one staged file into the queue. Runs off the main thread. Tests pass a slow or failing one.
    @ObservationIgnored private let copy: @Sendable (PendingUpload, URL) throws -> Void
    /// Files whose copy has not finished. They show as waiting at once and are not sent until the copy is done.
    @ObservationIgnored private var copying: [PendingUpload] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Names the run that owns `task`, so a run that was cancelled and replaced does not clear its successor's state when it ends.
    @ObservationIgnored private var run = UUID()
    /// Called after the Mac confirmed a file, so the list of meetings reads again.
    /// Called after each round of sending, whatever it confirmed.
    @ObservationIgnored var onDrained: @MainActor () -> Void = {}
    @ObservationIgnored var onConfirmed: @MainActor () async -> Void = {}

    static let appGroup = "group.dev.ironpet.app"

    /// The folder shared with the share extension. Without the app group, such as in a build that is not signed for it, the app's own folder.
    static func defaultQueue() -> MeetingUploadQueue {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return MeetingUploadQueue(folder: base.appendingPathComponent("MeetingUploads", isDirectory: true))
    }

    /// The folder of recordings, next to the uploads in the app group, so a recording is not lost when the app is killed.
    nonisolated static func defaultRecordings() -> MeetingRecordingQueue {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return MeetingRecordingQueue(folder: base.appendingPathComponent("MeetingRecordings", isDirectory: true))
    }

    init(queue: MeetingUploadQueue, transport: any MeetingUploadTransport, recordings: MeetingRecordingQueue? = nil,
         recordingTransport: (any MeetingRecordingTransport)? = nil, retryDelay: Duration = .seconds(30),
         copy: (@Sendable (PendingUpload, URL) throws -> Void)? = nil) {
        self.queue = queue
        self.copy = copy ?? { [queue] entry, source in try queue.copy(entry, from: source) }
        self.transport = transport
        self.recordings = recordings
        self.recordingTransport = recordingTransport
        self.retryDelay = retryDelay
        pending = queue.pending
    }

    var waiting: [PendingUpload] { pending.filter { $0.failure == nil } }
    var failed: [PendingUpload] { pending.filter { $0.failure != nil } }

    /// Recordings whose chunks or completion the Mac does not have yet, including the one that is running.
    private(set) var recordingsWaiting: [PendingRecording] = []
    /// Recordings the Mac refused, with its words.
    var failedRecordings: [PendingRecording] { recordingsWaiting.filter { $0.failure != nil } }

    func reload() {
        let listed = queue.pending
        // A copy lists its entry before the task that ran it reports back, so drop a copying row the queue already has.
        pending = listed + copying.filter { entry in !listed.contains { $0.id == entry.id } }
        recordingsWaiting = recordings?.pending ?? []
    }

    func dismiss(_ recording: PendingRecording) {
        recordings?.discard(recording.id)
        reload()
    }

    private var hasWork: Bool { waiting.contains { entry in !copying.contains { $0.id == entry.id } } || recordingsWaiting.contains { $0.failure == nil } }

    /// Queues the files the picker returned and starts sending. A file that is not m4a, mp3 or wav, or is over 1 GB, is refused at once
    /// with the Mac's own words and queues nothing. The others show as waiting now and are copied off the main thread, one after the
    /// other within one call. A copy that fails removes its row and shows the same refusal text as a file that cannot be read.
    func add(_ urls: [URL]) {
        var refusals: [String] = []
        var staged: [(entry: PendingUpload, url: URL, scoped: Bool)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            do { staged.append((try queue.stage(url), url, scoped)) } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                refusals.append((error as? MeetingUploadRefused)?.message ?? error.localizedDescription)
            }
        }
        message = refusals.isEmpty ? nil : refusals.joined(separator: "\n")
        copying += staged.map(\.entry)
        reload()
        guard !staged.isEmpty else { kick(); return }
        let copy = copy
        Task { [weak self] in
            for item in staged {
                let failure: String? = await Task.detached(priority: .userInitiated) {
                    defer { if item.scoped { item.url.stopAccessingSecurityScopedResource() } }
                    do { try copy(item.entry, item.url); return nil } catch {
                        return (error as? MeetingUploadRefused)?.message ?? error.localizedDescription
                    }
                }.value
                // Keep copying the rest if the model is gone, so every file's security scope is closed.
                guard let self else { continue }
                copying.removeAll { $0.id == item.entry.id }
                if let failure { message = [message, failure].compactMap { $0 }.joined(separator: "\n") }
                reload()
                kick()
            }
        }
    }

    func dismiss(_ upload: PendingUpload) {
        queue.dismiss(upload.id)
        reload()
    }

    /// Sends what waits. It tries again after a pause while the Mac cannot be reached, and stops when nothing waits.
    func kick() {
        reload()
        guard task == nil, hasWork else { return }
        sending = true
        let mine = UUID()
        run = mine
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                var confirmed = await self.queue.drain(using: self.transport)
                if let recordings = self.recordings, let transport = self.recordingTransport {
                    confirmed += await recordings.drain(using: transport)
                }
                self.reload()
                self.onDrained()
                if confirmed > 0 { await self.onConfirmed() }
                // A recording that is still running always has more to send, so the loop keeps its pace until it ends.
                if !self.hasWork { break }
                // While a recording runs, a new chunk lands every 30 seconds, so look again sooner than for a Mac that is away.
                let recording = self.recordingsWaiting.contains { !$0.stopped }
                try? await Task.sleep(for: recording ? min(self.retryDelay, .seconds(5)) : self.retryDelay)
            }
            guard let self, self.run == mine else { return }
            self.sending = false
            self.task = nil
        }
    }

    /// Tries at once, for the moments the Mac may be reachable again: the app came to the front, or the connection came back.
    func retryNow() {
        guard task != nil else { kick(); return }
        task?.cancel()
        task = nil
        kick()
    }

    func stop() {
        task?.cancel()
        task = nil
        sending = false
    }
}
