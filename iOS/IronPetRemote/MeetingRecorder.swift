import ActivityKit
import Foundation
import IronPetIntents
import IronPetKit
import Observation
import UIKit
import os

/// Starts and ends the Live Activity of a recording. Tests pass a fake, because Live Activities do not run in the simulator tests.
@MainActor
protocol RecordingActivityControlling: AnyObject {
    /// Shows the activity and says how the request ended. The implementation logs a refusal.
    @discardableResult func start(startedAt: Date) -> LiveActivityStart
    func update(_ content: MeetingRecordingAttributes.ContentState)
    /// Ends the activity with a last content that stays on the lock screen for a few seconds.
    func end(_ content: MeetingRecordingAttributes.ContentState)
}

@MainActor
final class RecordingActivity: RecordingActivityControlling {
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "recording-activity")
    private var activity: Activity<MeetingRecordingAttributes>?

    private let enabled: () -> Bool
    private let request: ActivityRequest<MeetingRecordingAttributes>

    init(enabled: @escaping () -> Bool = { ActivityAuthorizationInfo().areActivitiesEnabled },
         request: @escaping ActivityRequest<MeetingRecordingAttributes> = LiveActivityRequest.system()) {
        self.enabled = enabled
        self.request = request
    }

    func start(startedAt: Date) -> LiveActivityStart {
        // One the system or the person ended (the swipe, the eight hour limit) does not count as showing.
        if let activity, activity.activityState == .active { return .shown }
        let content = ActivityContent(state: MeetingRecordingAttributes.ContentState(phase: .recording), staleDate: nil)
        return LiveActivityRequest.run(attributes: MeetingRecordingAttributes(startedAt: startedAt), content: content, enabled: enabled,
                                       request: request, logger: Self.logger) { activity = $0 }
    }

    func update(_ content: MeetingRecordingAttributes.ContentState) {
        guard let activity else { return }
        Task { await activity.update(ActivityContent(state: content, staleDate: nil)) }
    }

    func end(_ content: MeetingRecordingAttributes.ContentState) {
        let ending = activity
        activity = nil
        Task { await ending?.end(ActivityContent(state: content, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(Self.lingerSeconds))) }
    }

    /// Ends every recording activity an earlier process left, with no linger. Runs once at launch, before any `start`.
    static func endLeftovers() {
        for activity in Activity<MeetingRecordingAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// How long the last content stays on the lock screen.
    private static let lingerSeconds: TimeInterval = 8
}

/// Records the room through the microphone and writes the audio as 30 second WAV chunks into `MeetingRecordingQueue`, which the upload
/// model sends to the Mac while recording goes on. The chunk is on disk before anything is sent, so a Mac that cannot be reached loses
/// nothing. Recording keeps going with the screen locked, because the app has the `audio` background mode and the engine runs a
/// `playAndRecord` session, the same one voice mode uses.
@MainActor @Observable
final class MeetingRecorder: RoomRecording {
    enum State: Equatable { case idle, starting, recording }

    private(set) var state: State = .idle
    private(set) var startedAt: Date?
    /// The recording that is running, so the list of waiting recordings does not show it twice.
    private(set) var currentID: String?
    /// What the user typed about the running recording. Each change is written to the recording's folder at once.
    var notes = "" {
        didSet { if let currentID { queue.setNotes(currentID, notes) } }
    }
    /// Why the last recording could not start or ended early, in words for the screen.
    var message: String?

    @ObservationIgnored private let queue: MeetingRecordingQueue
    @ObservationIgnored private let makeSource: () -> MicSource
    @ObservationIgnored private let activity: RecordingActivityControlling
    @ObservationIgnored private let control: RecordingControlState
    @ObservationIgnored private var throttle: ActivityThrottle<MeetingRecordingAttributes.ContentState>!
    @ObservationIgnored private var snapshot = MeetingActivitySnapshot()
    /// The recording that has stopped and whose Live Activity stays up while the phone or the Mac works on it, until `processing` ends it.
    @ObservationIgnored private var lingering: String?
    @ObservationIgnored private var source: MicSource?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?
    @ObservationIgnored private let isInBackground: () -> Bool
    @ObservationIgnored private var startCancelled = false
    /// Called after a chunk reached the disk and after the recording ended, so the upload model sends what waits.
    @ObservationIgnored var onChunk: @MainActor () -> Void = {}

    init(queue: MeetingRecordingQueue, makeSource: @escaping () -> MicSource = { EngineMicSource() }, activity: RecordingActivityControlling? = nil, control: RecordingControlState = RecordingControlState(), now: @escaping () -> Date = Date.init, schedule: @escaping ActivitySchedule = sleepThenRun, isInBackground: @escaping () -> Bool = MeetingRecorder.appIsInBackground) {
        self.queue = queue
        self.isInBackground = isInBackground
        self.control = control
        self.makeSource = makeSource
        self.activity = activity ?? RecordingActivity()
        throttle = ActivityThrottle(now: now, schedule: schedule) { [weak self] in self?.activity.update($0) }
        // A recording the app died in has its chunks on disk. It goes to the Mac as a meeting.
        queue.closeInterrupted()
        // The app died with a recording running, or this is a fresh start. The control must not show a recording that is gone.
        control.update(false)
        observer = NotificationCenter.default.addObserver(forName: .stopMeetingRecording, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }

    /// True when the app is not in the foreground. The system suspends it within seconds then, so nothing more happens to a stopped recording.
    static func appIsInBackground() -> Bool { UIApplication.shared.applicationState != .active }

    /// The app went to the background while a stopped recording's activity lingers. Nothing progresses from here, so the activity ends
    /// as queued, or with its failure.
    func enteredBackground() {
        guard lingering != nil, state != .recording else { return }
        if snapshot.failure != nil { snapshot.stage = .failed } else { snapshot.stage = .queued }
        lingering = nil
        throttle.reset()
        activity.end(MeetingActivityMapping.content(snapshot))
    }

    #if DEBUG
    /// For screenshots: the screen of a running recording, with no microphone.
    func loadPreview(notes: String) {
        state = .recording
        currentID = "preview"
        startedAt = Date()
        self.notes = notes
    }
    #endif

    var isRecording: Bool { state != .idle }
    var isStarting: Bool { state == .starting }
    var startFailure: String? { message }

    /// One recorder per queue folder. The tabs and a request that launched the app in the background share it, so a second recorder
    /// never closes the recording the first one has open (`closeInterrupted` in `init`).
    private static var byFolder: [String: MeetingRecorder] = [:]

    static func shared(for queue: MeetingRecordingQueue) -> MeetingRecorder {
        let key = queue.folderPath
        if let existing = byFolder[key] { return existing }
        let recorder = MeetingRecorder(queue: queue)
        byFolder[key] = recorder
        return recorder
    }

    func start() { start(requiringLiveActivity: false) }

    /// The system ends the process of an `AudioRecordingIntent` that returns without a running Live Activity and a running recording
    /// (an assertion in AppIntents, #964). The activity therefore starts before the microphone does, and a request that needs it
    /// stops here, with the reason in `message`, when the system refuses it. The first request is never throttled: the throttle
    /// only paces the updates after it.
    func start(requiringLiveActivity: Bool) {
        guard state == .idle else { return }
        message = nil
        startCancelled = false
        // The activity of the last recording ends here at the latest.
        if lingering != nil { lingering = nil; throttle.reset(); activity.end(MeetingActivityMapping.content(snapshot)) }
        snapshot = MeetingActivitySnapshot()
        let started = activity.start(startedAt: Date())
        throttle.reset(shown: MeetingActivityMapping.content(snapshot))
        if requiringLiveActivity, !started.isShown {
            message = Self.message(for: started)
            return
        }
        state = .starting
        let source = makeSource()
        self.source = source
        // The microphone stopped on its own (a route change, a call). What was captured is kept and sent.
        source.onFailure = { [weak self] reason in Task { @MainActor in self?.message = reason } }
        source.onInterrupted = { [weak self] reason in Task { @MainActor in self?.message = reason; self?.show { $0.interruption = reason } } }
        task = Task { [weak self] in
            do {
                let stream = try await source.start()
                guard let self else { return }
                if self.startCancelled {
                    // Stop was pressed or the request timed out while the microphone started.
                    source.stop()
                    self.finish(failure: nil)
                    return
                }
                try await self.run(stream)
            } catch {
                self?.finish(failure: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// What the person reads when a request from the system cannot show its Live Activity.
    static func message(for start: LiveActivityStart) -> String? {
        switch start {
        case .shown: nil
        case .disabled: "Live Activities are off for IronPet. Turn them on in Settings > IronPet, because iOS needs one to record from the background."
        case .refused(let refusal): "iOS refused the Live Activity that recording from the background needs: \(refusal.reason)"
        }
    }

    /// Ends the recording. The audio so far becomes a meeting.
    func stop() {
        guard state != .idle else { return }
        if state == .starting { startCancelled = true }
        source?.stop()
    }

    private func run(_ stream: AsyncStream<Data>) async throws {
        let recording = try queue.begin()
        let started = recording.startedAt
        notes = ""
        currentID = recording.id
        startedAt = started
        state = .recording
        control.update(true)
        var buffer = Data()
        for await pcm in stream {
            show { $0.level = VoiceModel.level(of: pcm) }
            buffer.append(pcm)
            while buffer.count >= MeetingRecordingFormat.chunkBytes {
                try write(buffer.prefix(MeetingRecordingFormat.chunkBytes), to: recording.id)
                buffer.removeFirst(MeetingRecordingFormat.chunkBytes)
            }
        }
        // The stream ended: Stop, or the microphone went away. The rest of the last chunk is kept.
        show { $0.stage = .saving }
        if !buffer.isEmpty { try write(buffer, to: recording.id) }
        queue.stop(recording.id)
        finish(failure: nil)
    }

    /// Where a recording that has stopped is now. The transport that works on it reports: the phone while it transcribes, the Mac
    /// once it holds the whole recording. A `final` stage ends the Live Activity. Reports for any other recording are ignored.
    func processing(_ id: String, _ stage: MeetingActivitySnapshot.Stage, final: Bool) {
        guard lingering == id, state != .recording else { return }
        snapshot.stage = stage
        let content = MeetingActivityMapping.content(snapshot)
        if final {
            lingering = nil
            throttle.reset()
            activity.end(content)
        } else {
            throttle.submit(content)
        }
    }

    /// The queue ran out of tries for now. A recording the Mac refused stays in it with its reason and is never reported, so this ends
    /// its activity.
    func drained() {
        guard let id = lingering, state != .recording, let waiting = queue.pending.first(where: { $0.id == id }) else { return }
        // Still waiting after a drain with nothing more to run: the model is not ready or the Mac is away.
        if let failure = waiting.failure {
            snapshot.failure = failure
            processing(id, .failed, final: true)
        } else {
            processing(id, .queued, final: true)
        }
    }

    /// The one way the recorder changes what the Live Activity shows: it changes the snapshot, and the mapping and the throttle do the rest.
    private func show(_ change: (inout MeetingActivitySnapshot) -> Void) {
        change(&snapshot)
        guard state == .recording else { return }
        throttle.submit(MeetingActivityMapping.content(snapshot))
    }

    private func write(_ pcm: Data, to id: String) throws {
        try queue.append(id, wav: MeetingRecordingFormat.wav(pcm: Data(pcm)))
        onChunk()
    }

    private func finish(failure: String?) {
        if let failure { message = failure }
        for recording in queue.pending where !recording.stopped { queue.stop(recording.id) }
        snapshot.stage = .queued
        // A recording with no audio is dropped by the queue and never reported, so nothing would end its activity.
        if let id = currentID, (queue.pending.first { $0.id == id }?.chunkCount ?? 0) > 0 {
            // The activity follows the recording through the queue. `processing` ends it.
            lingering = id
            throttle.submit(MeetingActivityMapping.content(snapshot))
        } else {
            snapshot.stage = .failed
            snapshot.failure = "No audio was recorded."
            throttle.reset()
            activity.end(MeetingActivityMapping.content(snapshot))
        }
        control.update(false)
        source?.stop()
        source = nil
        task = nil
        startedAt = nil
        currentID = nil
        state = .idle
        // The app is suspended within seconds in the background, so nothing more happens to this recording while it runs.
        if isInBackground() { enteredBackground() }
        onChunk()
    }
}
