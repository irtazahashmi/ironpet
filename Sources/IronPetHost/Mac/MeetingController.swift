import AppKit
import AVFoundation
import Combine
import Foundation
import IronPetCore
import IronPetKit
import IronPetMacServer

/// One chunk on its way through transcription.
package struct MeetingJob: Equatable {
    package enum State: Equatable {
        /// Waiting for its first attempt, or for the next one after a failure.
        case waiting(attempts: Int, lastError: String?, notBefore: Date)
        case running(attempts: Int)
        case done
        case failed(reason: String)
    }

    package var chunk: ChunkInfo
    package var state: State

    package init(chunk: ChunkInfo, state: State) {
        self.chunk = chunk
        self.state = state
    }
}

/// The state machine behind meeting transcripts: choosing a source, recording, transcribing what is left,
/// summarizing, done. The panel, the menu, the hotkey and the `--test-mode` endpoints all drive this one object.
@MainActor
package final class MeetingController: ObservableObject {
    /// Fires before anything the panel or the API reads changes. It follows `objectWillChange`, so `MeetingRecorder` clients
    /// need no Combine.
    package let changes = ChangeSignal()
    private var changeForwarding: AnyCancellable?

    package typealias Phase = MeetingPhase

    /// Minimum and maximum chunk length. Tests and `--test-mode` override them.
    package struct ChunkLengths {
        package init(minSeconds: Double = Double(Chunker.defaultMin) / Double(WAV.sampleRate), maxSeconds: Double = Double(Chunker.defaultMax) / Double(WAV.sampleRate)) {
            self.minSeconds = minSeconds
            self.maxSeconds = maxSeconds
        }

        package var minSeconds: Double
        package var maxSeconds: Double

        /// A test chunk length: closes at the first silence after 60% of it, and never runs past it.
        package static func test(_ seconds: Double) -> ChunkLengths { ChunkLengths(minSeconds: seconds * 0.6, maxSeconds: seconds) }
    }

    package typealias SummaryState = MeetingSummaryState

    @Published package private(set) var phase: Phase = .idle
    @Published package private(set) var apps: [AudioApp] = []
    @Published package var choice: AudioChoice = .allSystemAudio
    /// Shown in the picker, for example when system audio could not be started.
    @Published package private(set) var notice: String?
    @Published package private(set) var lines: [MeetingLine] = []
    @Published package private(set) var jobs: [MeetingJob] = []
    @Published package private(set) var summary: SummaryState = .none
    @Published package private(set) var appName = ""
    /// The meeting records the microphone alone, so the panel shows one level row and the lines are not Me or Them.
    @Published package private(set) var isRoom = false
    /// The voices found in this meeting, for the "Who is this?" list.
    @Published package private(set) var speakerTable = MeetingSpeakerTable()
    /// Names were given after the summary was written, so it still says "Speaker 1".
    @Published package private(set) var namesChangedSinceSummary = false
    /// A summary-only regeneration started from the naming flow is running.
    @Published package private(set) var regeneratingSummary = false
    package private(set) var startedAt: Date?
    package private(set) var folder: URL?
    /// Who the call app showed as speaking, while a Zoom, Teams or Meet call records. Names and times only.
    private var callTimeline = SpeakerTimeline()
    /// Each voice's speaking times in meeting seconds, to name it from `callTimeline`.
    private var callTurns: [Int: [ClosedRange<TimeInterval>]] = [:]
    private var rosterSampler: CallRosterSampler?
    /// Who the call app shows as speaking right now, for the recording pill.
    package private(set) var currentSpeaker: String?
    package let myLevels = LevelBuffer()
    package let theirLevels = LevelBuffer()

    package var isEnabled: () -> Bool = { ConfigStore.shared.config.meetings.enabled }
    /// Speaker recognition is off unless the user turned it on in Settings.
    package var recogniseSpeakers: () -> Bool = { ConfigStore.shared.config.meetings.recogniseSpeakers }
    /// True once the diarization models are on disk. A meeting never downloads them.
    package var speakerModelsReady: () -> Bool = { MainActor.assumeIsolated { SpeakerModels.shared.isReady } }
    package var diarizer: SpeakerDiarizing = TrackedDiarizer(FluidDiarizer())
    package var voiceStore: VoiceStore = .unwired
    /// Starts the summary agent. `AppDelegate` sets the Mac one.
    package var spawner: ProcessSpawner = UnsupportedProcessSpawner()
    /// Looks up the summary agent. Tests give a scripted one.
    package var findSummaryAgent: (String) -> ACPAgent? = { AgentCatalog.agent(id: $0) }
    /// The voice server's key, read once per meeting. `AppDelegate` sets the one the regenerator shares.
    package var keyCache = KeyCache(voiceKey: .unsupported)
    /// Where meeting folders go. Tests point it at a temporary directory.
    package var meetingsRoot: URL = Paths.meetings
    /// Where Open transcript, Open summary and Open in chat put the copies of a meeting text that lives in the database.
    package var meetingTextDirectory: URL = Paths.attachments
    package lazy var makeTranscriber: () -> Transcriber = { [weak self] in
        let voice = ConfigStore.shared.config.voice
        return Transcriber.configured(voice, apiKey: self?.keyCache.key(), usageFeature: .meetingTranscription).withVocabulary()
    }

    package typealias KeyCache = MeetingKeyCache
    package var meetingConfig: () -> Config.Meetings = { ConfigStore.shared.config.meetings }
    package var rememberChoice: (String) -> Void = { key in ConfigStore.shared.update { $0.meetings.lastApp = key } }
    /// Seconds to wait before retrying a chunk that failed `attempts` times. Tests shorten it.
    package var backoff: (Int) -> TimeInterval = { min(60, 5 * pow(2, Double($0 - 1))) }
    /// Shows the one-time consent notice; true to go on. `--test-mode` skips it.
    package var confirmConsent: () -> Bool = { true }
    /// Whether the microphone may be used, asking the first time. The Swift app and the server use the same check.
    package var microphoneAllowed: () async -> Bool = {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
    /// Whether Screen & System Audio Recording is granted, asked without a prompt.
    package var screenPermission: () -> Bool = { CGPreflightScreenCaptureAccess() }
    /// Raises the system prompt. The Swift app also opens System Settings when the prompt does not appear.
    package var requestScreenPermission: () -> Void = { _ = CGRequestScreenCaptureAccess() }
    package var runningApps: () -> [AudioApp] = { AudioApps.running() }
    /// Whether this Mac transcribes and summarises the meeting it records (sync step 7e). False on a Mac that is not the job host: the
    /// recording is only kept, and the job host fetches its audio through sync and makes the text. Read when a recording starts.
    package var processesHere: () -> Bool = { true }
    private var processingHere = true
    /// The panel appears and disappears with the phase.
    package var onSummaryReady: ((URL) -> Void)?
    /// Called after the user named a speaker in this meeting, with the trimmed name and the meeting's folder.
    package var onSpeakerNamed: ((_ name: String, _ folder: URL) -> Void)?
    package var onOpenInChat: (([URL]) -> Void)?
    /// Opens a meeting file. Tests replace it.
    package var openFile: (URL) -> Void = { _ in }
    package var onChange: (() -> Void)?
    /// Where `meetings.changed` is published for API clients.
    package weak var events: APIEventBus?

    private func didChange() {
        events?.publish(.meetingsChanged)
        onChange?()
    }
    /// Opens Settings → Meetings, where unnamed voices are labelled.
    package var onLabelSpeakers: (() -> Void)?
    /// Rebuilds the summary of a meeting folder from its transcript. True when summary.md was replaced.
    package var regenerateSummaryOf: ((URL) async -> Bool)?
    /// Agent and model of the last summary run, for `GET /test/meeting`.
    package private(set) var lastSummaryRequest: (agent: String, model: String?)?
    package private(set) var summaryNotified: [String] = []

    private var recorders: [MeetingTrack: TrackRecorder] = [:]
    private var sources: [MeetingTrack: TrackSource] = [:]
    private var chunkLengths = ChunkLengths()
    private var timer: Timer?
    private var pumping = false
    private var inFlight: Task<Void, Never>?
    /// Ends the attempt that `inFlight` runs when it has not answered after `chunkTimeout`.
    private var attemptTimer: Task<Void, Never>?
    /// Names the attempt that is in flight. A result for an older one (cancelled, or timed out) is ignored.
    private var attemptToken = 0
    /// How long one transcription attempt of a chunk may take. HTTP gives up after 120 s a request, with at most two requests, and a
    /// chunk is at most 300 s of audio, so a normal attempt is far below this.
    package var chunkTimeout: TimeInterval = 600
    private var summaryRunner: ACPBackend?
    private var summaryTimeout: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?
    /// Whether a start is waiting for permissions or opening the microphone. The wake phrase stays quiet meanwhile and the
    /// picker shows that the microphone is opening.
    @Published package private(set) var isStarting = false
    private var startAttempt = 0
    /// Bumped by `reset()`, so a request still in flight for a discarded meeting is ignored when it answers.
    private var generation = 0
    /// Failed chunks are retried by the user after the meeting; this makes one try per chunk then.
    private var finalPass = false

    package static let consentKey = "meetingConsentShown"

    package init() {
        changeForwarding = objectWillChange.sink { [weak self] _ in self?.changes.send() }
    }

    package nonisolated static func hotkey(in config: Config) -> String? {
        guard config.meetings.enabled, !config.hotkeys.meeting.isEmpty else { return nil }
        return config.hotkeys.meeting
    }

    package var isRecording: Bool { phase == .recording || phase == .finishing }
    package var isBusy: Bool { phase != .idle && phase != .done }
    package var transcriptURL: URL? { folder?.appendingPathComponent("transcript.md") }
    package var summaryURL: URL? { folder?.appendingPathComponent("summary.md") }

    package var counts: (done: Int, waiting: Int, failed: Int) {
        var result = (done: 0, waiting: 0, failed: 0)
        for job in jobs {
            switch job.state {
            case .done: result.done += 1
            case .waiting, .running: result.waiting += 1
            case .failed: result.failed += 1
            }
        }
        return result
    }

    /// The newest transcript lines, for the panel.
    package var recentLines: [MeetingLine] {
        Array(lines.sorted { $0.start < $1.start }.suffix(4))
    }

    /// For the preview renderer: the bubble of a running recording, with nothing captured.
    package func loadPreviewRecording(folder: URL, appName: String, lines: [MeetingLine] = [], waiting: Bool = false) {
        self.folder = folder
        self.appName = appName
        self.lines = lines
        if waiting {
            let chunk = ChunkInfo(track: .them, index: 0, url: folder, offset: 0, duration: 30, silent: false)
            jobs = [MeetingJob(chunk: chunk, state: .waiting(attempts: 0, lastError: nil, notBefore: .distantFuture))]
        }
        startedAt = Date().addingTimeInterval(-754)
        setPhase(.recording)
    }

    // MARK: Start

    /// Opens the source picker. Nothing is recorded, and no permission is asked for, until the user starts.
    package func showPicker() {
        guard isEnabled(), phase == .idle || phase == .done else { return }
        reset()
        apps = runningApps()
        choice = AudioApps.preselect(from: apps, remembered: meetingConfig().lastApp)
        notice = nil
        setPhase(.choosing)
    }

    /// Closes the picker without recording.
    package func dismiss() {
        guard phase == .choosing || phase == .done else { return }
        // Closing the "meeting saved" bubble must not lose the voices that still need a name: Settings → Meetings
        // lists them until the next meeting starts.
        if phase == .done, !speakersToName.isEmpty {
            setPhase(.idle)
            return
        }
        reset()
        setPhase(.idle)
    }

    /// Called right before the meeting's microphone opens. The wake phrase closes its own microphone here.
    package var willOpenMicrophone: () -> Void = {}

    /// The name the next `start()` gives the meeting. Cleared when that start reads it.
    package var pendingTitle: String?

    /// Starts recording from the picker: the microphone as Me and `choice` as Them, or with Room the microphone alone.
    package func start() {
        let title = pendingTitle
        pendingTitle = nil
        guard phase == .choosing, !isStarting else { return }
        if !UserDefaults.standard.bool(forKey: Self.consentKey) {
            guard confirmConsent() else { return }
            UserDefaults.standard.set(true, forKey: Self.consentKey)
        }
        let picked = choice
        let expected = generation
        startAttempt += 1
        let attempt = startAttempt
        isStarting = true
        Task {
            defer { if startAttempt == attempt { isStarting = false } }
            guard isEnabled() else { return }
            guard await microphoneAllowed() else {
                // The user closed the picker while the permission prompt was open.
                guard expected == generation else { return }
                return fail("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.")
            }
            // A room meeting listens to the microphone only, so the screen recording permission is neither checked nor asked.
            let room = picked == .room
            if !room, !screenPermission() {
                requestScreenPermission()
                return fail(MeetingError.captureDenied.localizedDescription)
            }
            guard expected == generation else { return }
            var system: SystemAudioSource?
            if !room {
                let source = SystemAudioSource(choice: picked)
                source.onStop = { [weak self] error in
                    Task { @MainActor in self?.sourceStopped(.them, error) }
                }
                system = source
            }
            willOpenMicrophone()
            let micSource = MicrophoneSource()
            micSource.logKind = "meeting"
            let mic = LocalTrack(micSource)
            mic.onFailure = { [weak self] message in
                Task { @MainActor in self?.micFailed(message) }
            }
            await begin(mic: mic, them: system, room: room, appName: room ? AudioApps.roomMeetingName : picked.name,
                        lengths: ChunkLengths(), expected: expected, title: title, rosterReader: Self.rosterReader(for: picked))
            if phase == .recording { rememberChoice(picked.key) }
        }
    }

    /// `--test-mode`: records from WAV files instead of live sources, through the same pipeline. With `them` nil,
    /// the Them track is real: all system audio through ScreenCaptureKit. With `room`, the one file is the room
    /// microphone and there is no Them track.
    package func startTest(mic: URL, them: URL?, room: Bool = false, appName: String, lengths: ChunkLengths, title: String? = nil,
                           rosterReader: CallRosterReading? = nil) throws {
        guard isEnabled(), phase == .idle || phase == .done || phase == .choosing else { return }
        reset()
        let micSource = try FileSource(url: mic)
        let themTrack: TrackSource?
        if room {
            themTrack = nil
        } else if let them {
            themTrack = LocalTrack(try FileSource(url: them))
        } else {
            guard screenPermission() else { throw MeetingError.captureDenied }
            themTrack = SystemAudioSource(choice: .allSystemAudio)
        }
        setPhase(.choosing)
        let expected = generation
        startAttempt += 1
        let attempt = startAttempt
        isStarting = true
        Task {
            defer { if startAttempt == attempt { isStarting = false } }
            await begin(mic: LocalTrack(micSource), them: themTrack, room: room,
                        appName: room ? AudioApps.roomMeetingName : appName, lengths: lengths, expected: expected, title: title,
                        rosterReader: rosterReader)
        }
    }

    /// The reader for the app being recorded, or nil for an app with none. Each call app gets its own reader.
    private static func rosterReader(for choice: AudioChoice) -> CallRosterReading? {
        guard case .app(let app) = choice else { return nil }
        return MacServerCalls.rosterReader(bundleID: app.bundleID)
    }

    private func begin(mic: TrackSource, them: TrackSource?, room: Bool, appName: String, lengths: ChunkLengths,
                       expected: Int, title: String? = nil, rosterReader: CallRosterReading? = nil) async {
        // Cancelled while permissions were being checked.
        guard expected == generation else { return }
        let start = Date()
        let folder = MeetingLibrary.newFolder(for: start, in: meetingsRoot)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return fail("Could not create \(folder.path): \(error.localizedDescription)")
        }
        reset(keepStarting: true)
        processingHere = processesHere()
        // A quit or crash leaves this file, and the next launch finishes the meeting (`MeetingsAPI.finishUnfinished`). A Mac that only
        // keeps the recording makes no text, so there is nothing to finish.
        if processingHere { MeetingUnfinished.mark(folder) }
        let started = generation
        // A title given at the start, such as a calendar event's, is the accepted title from the first second.
        if let title { try? MeetingSuggestions.setTitle(title, in: folder) }
        self.folder = folder
        self.startedAt = start
        self.appName = appName
        isRoom = room
        chunkLengths = lengths
        var pairs: [(MeetingTrack, TrackSource, LevelBuffer)] = room ? [(.room, mic, myLevels)] : [(.me, mic, myLevels)]
        if let them, !room { pairs.append((.them, them, theirLevels)) }
        var createdRecorders: [TrackRecorder] = []
        for (track, source, _) in pairs {
            let recorder = TrackRecorder(track: track, folder: folder, chunker: Chunker(
                minSamples: Int(lengths.minSeconds * Double(WAV.sampleRate)),
                maxSamples: Int(lengths.maxSeconds * Double(WAV.sampleRate))))
            recorder.onChunk = { [weak self] info in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.chunkClosed(info) } }
            }
            recorders[track] = recorder
            sources[track] = source
            createdRecorders.append(recorder)
        }
        do {
            for (track, source, levels) in pairs {
                guard started == generation, let recorder = recorders[track] else { break }
                try await source.start(level: { levels.record($0) }, samples: { recorder.ingest($0) })
                guard started == generation else { break }
                recorder.start()
            }
        } catch {
            for source in pairs.map(\.1) { source.stop() }
            for recorder in createdRecorders { recorder.onChunk = nil; recorder.finish { _ in } }
            try? FileManager.default.removeItem(at: folder)
            // Cancelled while starting: leave whatever state or newer meeting replaced this attempt untouched.
            guard started == generation else { return }
            recorders = [:]
            sources = [:]
            self.folder = nil
            self.startedAt = nil
            return fail("Could not start recording: \(error.localizedDescription)")
        }
        // The user cancelled while the sources were starting: stop them, and keep nothing.
        guard started == generation else {
            for (_, source, _) in pairs { source.stop() }
            for recorder in createdRecorders { recorder.onChunk = nil; recorder.finish { _ in } }
            try? FileManager.default.removeItem(at: folder)
            return
        }
        notice = nil
        writeTranscript()
        let timer = Timer(timeInterval: LevelBuffer.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        setPhase(.recording)
        if let rosterReader, !room, them != nil, recogniseSpeakers() { startRoster(rosterReader, since: start) }
    }

    /// Reads the call app's window once a second and records who it showed as speaking.
    private func startRoster(_ reader: CallRosterReading, since start: Date) {
        let sampler = CallRosterSampler(reader: reader, frameReader: reader is ZoomRosterReader ? ZoomSpeakerFrameReader() : nil)
        rosterSampler = sampler
        let started = generation
        sampler.start { [weak self] at, speaker in
            guard let self, started == generation, phase == .recording else { return }
            callTimeline.record(at: at.timeIntervalSince(start), speaker: speaker)
            if currentSpeaker != speaker { currentSpeaker = speaker; didChange() }
        }
    }

    /// The microphone died mid-meeting. The other track keeps recording, and the notice tells the user.
    private func micFailed(_ message: String) {
        guard phase == .recording else { return }
        notice = (isRoom ? "The microphone stopped recording. " : "Your side of the call stopped recording. ") + message
        objectWillChange.send()
        didChange()
    }

    private func fail(_ message: String) {
        notice = message
        // Back to the picker, so the user can pick again or cancel.
        if phase != .choosing { setPhase(.choosing) } else { objectWillChange.send(); didChange() }
    }

    private var tickCount = 0

    private func tick() {
        myLevels.tick()
        theirLevels.tick()
        tickCount += 1
        // Housekeeping once a second: retries whose back-off has passed.
        if tickCount % Int(1 / LevelBuffer.tickInterval) == 0 { pump() }
    }

    // MARK: Stop

    /// Ends the recording, transcribes what is left, and then summarizes.
    package func stop() {
        guard phase == .recording else { return }
        rosterSampler?.stop()
        rosterSampler = nil
        setPhase(.finishing)
        timer?.invalidate()
        timer = nil
        for source in sources.values { source.stop() }
        sources = [:]
        let recorders = self.recorders
        self.recorders = [:]
        let generation = self.generation
        Task {
            for recorder in recorders.values {
                let info: ChunkInfo? = await withCheckedContinuation { continuation in
                    recorder.finish { continuation.resume(returning: $0) }
                }
                // Hop through the main queue so chunks that closed a moment ago are queued first.
                if let info { await MainActor.run { chunkClosed(info) } }
            }
            // Cancelled, or a new meeting started, while the recorders finished.
            guard generation == self.generation else { return }
            finalPass = true
            makeAllDue()
            pump()
        }
    }

    /// Stops recording and deletes the meeting folder. No agent runs.
    package func discard() {
        guard phase == .recording || phase == .finishing else { return }
        timer?.invalidate()
        timer = nil
        for source in sources.values { source.stop() }
        sources = [:]
        let recorders = self.recorders
        self.recorders = [:]
        inFlight?.cancel()
        let folder = self.folder
        reset()
        // Delete only after every recorder's queue has finished its last write.
        let group = DispatchGroup()
        for recorder in recorders.values {
            recorder.onChunk = nil
            group.enter()
            recorder.finish { _ in group.leave() }
        }
        group.notify(queue: .global()) {
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
        setPhase(.idle)
    }

    /// Asks whether to discard. True to go on. The Swift app shows an alert, and the server, which has no window, discards at once.
    package var askDiscard: () -> Bool = { true }
    /// What the close button asks. The server has no window and saves.
    package var askEnd: () -> EndChoice = { .save }

    /// The panel's Cancel button: asks first.
    package func confirmDiscard() {
        if askDiscard() { discard() }
    }

    /// What the close button's alert does for each button.
    package enum EndChoice: Equatable { case save, continueRecording, discard }

    /// The recording bubble's close button: asks whether to save, keep recording or discard.
    package func confirmEnd() {
        guard phase == .recording else { return }
        switch askEnd() {
        case .save: stop()
        case .continueRecording: break
        case .discard: discard()
        }
    }

    /// For quitting the app mid-meeting: writes the audio captured so far, and marks what was not yet transcribed.
    package func prepareForQuit() {
        guard phase == .recording || phase == .finishing else { return }
        timer?.invalidate()
        for source in sources.values { source.stop() }
        let reason = "ironpet quit before it was transcribed"
        for index in jobs.indices {
            switch jobs[index].state {
            case .waiting, .running: jobs[index].state = .failed(reason: reason)
            default: break
            }
        }
        for recorder in recorders.values {
            recorder.onChunk = nil
            let box = ChunkBox()
            let semaphore = DispatchSemaphore(value: 0)
            recorder.finish { info in
                box.info = info
                semaphore.signal()
            }
            semaphore.wait()
            if let info = box.info { jobs.append(MeetingJob(chunk: info, state: .failed(reason: reason))) }
        }
        writeTranscript()
    }

    private final class ChunkBox: @unchecked Sendable { var info: ChunkInfo? }

    // MARK: Chunks

    private func chunkClosed(_ info: ChunkInfo) {
        guard folder != nil, phase == .recording || phase == .finishing else { return }
        if info.silent || !processingHere {
            jobs.append(MeetingJob(chunk: info, state: .done))
        } else {
            jobs.append(MeetingJob(chunk: info, state: .waiting(attempts: 0, lastError: nil, notBefore: Date())))
        }
        pump()
    }

    private func makeAllDue() {
        for index in jobs.indices {
            if case .waiting(let attempts, let error, _) = jobs[index].state {
                jobs[index].state = .waiting(attempts: attempts, lastError: error, notBefore: .distantPast)
            }
        }
    }

    /// Starts the next chunk that is due. One request at a time, oldest chunk first.
    private func pump() {
        guard !pumping, phase == .recording || phase == .finishing || phase == .done || phase == .summarizing else { return }
        let now = Date()
        let due = jobs.indices.filter {
            if case .waiting(_, _, let notBefore) = jobs[$0].state { return notBefore <= now }
            return false
        }.min { jobs[$0].chunk.offset < jobs[$1].chunk.offset }
        guard let index = due, case .waiting(let attempts, _, _) = jobs[index].state else {
            settleIfFinished()
            return
        }
        pumping = true
        jobs[index].state = .running(attempts: attempts)
        let chunk = jobs[index].chunk
        let make = makeTranscriber
        let generation = self.generation
        attemptToken += 1
        let token = attemptToken
        attemptTimer?.cancel()
        let limit = chunkTimeout
        attemptTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled else { return }
            self?.attemptTimedOut(token: token, generation: generation, limit: limit)
        }
        // Only the other side of the call, or the room, is split into speakers, and only when the feature is on and its
        // models are already downloaded. Otherwise nothing is called.
        let diarizer: SpeakerDiarizing? = chunk.track.hasSeveralVoices && recogniseSpeakers() && speakerModelsReady() ? self.diarizer : nil
        inFlight = Task.detached { [weak self] in
            let result: Result<[TimedSegment], Error>
            var speakers: ChunkDiarization?
            do {
                let transcriber = make()
                let wav = try Data(contentsOf: chunk.url)
                result = .success(try await GraphicsFootprint.track("meeting.transcribe") { try await transcriber.transcribeSegments(wav: wav) })
                // A diarization failure is not a transcription failure: the lines keep the track name.
                if let diarizer { speakers = try? await diarizer.diarize(wav: chunk.url) }
            } catch {
                result = .failure(error)
            }
            await self?.completed(chunk, attempts: attempts, generation: generation, token: token, result, speakers: speakers)
        }
    }

    private func completed(_ chunk: ChunkInfo, attempts: Int, generation: Int, token: Int, _ result: Result<[TimedSegment], Error>,
                           speakers: ChunkDiarization? = nil) {
        // An attempt that timed out was cancelled and replaced. Its late answer, or its cancellation, must not touch the new attempt.
        guard generation == self.generation, token == attemptToken, pumping else { return }
        attemptTimer?.cancel()
        attemptTimer = nil
        pumping = false
        guard let index = jobs.firstIndex(where: { $0.chunk.url == chunk.url }), phase != .idle else { return }
        switch result {
        case .success(let segments):
            jobs[index].state = .done
            var turns: [SpeakerTurn] = []
            if let speakers, chunk.track.hasSeveralVoices {
                let ids = speakerTable.link(speakers, chunkURL: chunk.url, store: voiceStore.candidates)
                for speaker in speakers.speakers {
                    guard let id = ids[speaker.localId] else { continue }
                    turns += speaker.turns.map { SpeakerTurn(speakerId: id, start: $0.lowerBound, end: $0.upperBound) }
                    callTurns[id, default: []] += speaker.turns.map { ($0.lowerBound + chunk.offset)...($0.upperBound + chunk.offset) }
                }
                if !callTimeline.samples.isEmpty { speakerTable.nameFromCall(turns: callTurns, timeline: callTimeline) }
            }
            lines += MeetingTranscript.lines(from: segments, track: chunk.track, offset: chunk.offset, turns: turns)
            refreshSpeakerNames()
            writeTranscript()
        case .failure(let error) where error is CancellationError:
            jobs[index].state = .waiting(attempts: attempts, lastError: nil, notBefore: .distantPast)
        case .failure(let error):
            attemptFailed(at: index, attempts: attempts, reason: error.localizedDescription)
        }
        objectWillChange.send()
        didChange()
        pump()
    }

    /// The last pass gives a chunk one try and then marks it failed. Before it, the chunk waits and is tried again.
    private func attemptFailed(at index: Int, attempts: Int, reason: String) {
        if finalPass {
            jobs[index].state = .failed(reason: reason)
            writeTranscript()
        } else {
            jobs[index].state = .waiting(attempts: attempts + 1, lastError: reason,
                                         notBefore: Date().addingTimeInterval(backoff(attempts + 1)))
        }
    }

    /// The attempt in flight did not answer within `chunkTimeout`: cancels it and goes on as for any other failure, so a chunk that
    /// never answers cannot keep the meeting in `finishing`.
    private func attemptTimedOut(token: Int, generation: Int, limit: TimeInterval) {
        guard generation == self.generation, token == attemptToken, pumping,
              let index = jobs.firstIndex(where: { if case .running = $0.state { return true } else { return false } }),
              case .running(let attempts) = jobs[index].state else { return }
        inFlight?.cancel()
        inFlight = nil
        attemptTimer = nil
        attemptToken += 1
        pumping = false
        attemptFailed(at: index, attempts: attempts, reason: Self.timeoutReason(limit))
        objectWillChange.send()
        didChange()
        pump()
    }

    package nonisolated static func timeoutReason(_ seconds: TimeInterval) -> String {
        if seconds >= 60 {
            let minutes = Int((seconds / 60).rounded())
            return "transcription did not finish within \(minutes) minute\(minutes == 1 ? "" : "s")"
        }
        let whole = Int(seconds.rounded())
        return "transcription did not finish within \(whole) second\(whole == 1 ? "" : "s")"
    }

    /// When recording has ended and no chunk is left to try, finishes the meeting.
    private func settleIfFinished() {
        guard !pumping, finalPass else { return }
        let open = jobs.contains {
            switch $0.state {
            case .waiting, .running: return true
            default: return false
            }
        }
        guard !open else { return }
        if phase == .finishing { conclude() }
    }

    /// Tries every failed chunk again, once. For the panel's Retry button.
    package func retryFailed() {
        guard phase == .done || phase == .summarizing, counts.failed > 0 else { return }
        for index in jobs.indices {
            if case .failed = jobs[index].state {
                jobs[index].state = .waiting(attempts: 0, lastError: nil, notBefore: .distantPast)
            }
        }
        finalPass = true
        pump()
        objectWillChange.send()
    }

    // MARK: Transcript

    private func writeTranscript() {
        // A recording left to the job host has no transcript here, not even the header: a transcript on disk is read as this Mac's own work.
        guard processingHere, let folder, let startedAt else { return }
        let missed = jobs.compactMap { job -> MissedRange? in
            guard case .failed(let reason) = job.state else { return nil }
            return MissedRange(track: job.chunk.track, start: job.chunk.offset,
                               end: job.chunk.offset + job.chunk.duration, reason: reason)
        }
        let text = MeetingTranscript.render(startedAt: startedAt, appName: appName, lines: lines, missed: missed)
        do {
            try MeetingStore.writeTranscript(text, in: folder, date: startedAt, isRoom: isRoom)
        } catch {
            NSLog("ironpet: could not write transcript: \(error)")
        }
    }

    // MARK: Speakers

    /// Writes each line's display name from the speaker table, so a name given once shows on every line of that voice.
    private func refreshSpeakerNames() {
        for index in lines.indices {
            guard let id = lines[index].speakerId, let speaker = speakerTable.speaker(id) else { continue }
            lines[index].speaker = speaker.displayName
        }
    }

    /// Voices to ask about, longest talker first.
    package var speakersToName: [MeetingSpeaker] {
        speakerTable.speakers.filter(\.needsName).sorted { $0.seconds > $1.seconds }
    }

    package var hasSpeakersToName: Bool { !speakersToName.isEmpty }

    /// One transcript line from this voice, for the name field's autocomplete.
    /// Names in the voice store. Reads and decrypts the file, so views call it once, not on every render.
    package var storedNames: [String] { voiceStore.voices().map(\.name) }

    package func knownNames(stored: [String]) -> [String] {
        var names = stored
        for speaker in speakerTable.speakers { if let name = speaker.name, !names.contains(name) { names.append(name) } }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// One transcript line from this voice, to show beside the clip.
    package func sampleLine(for id: Int) -> String? {
        lines.filter { $0.speakerId == id }.max { $0.text.count < $1.text.count }?.text
    }

    /// Names already enrolled in this meeting, so a person split into two voices counts the meeting once.
    private var enrolledNames = Set<String>()

    /// The user named a voice. Every line of it shows the name, the saved transcript is written again, and the voice goes into the
    /// store when it has enough speech and the feature is on.
    package func nameSpeaker(_ id: Int, as name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let speaker = speakerTable.speaker(id) else { return }
        let oldLabel = speaker.displayName
        speakerTable.setName(id, name)
        if recogniseSpeakers(), !speaker.mixed {
            // A person split into two voices still counts the meeting once.
            let first = !enrolledNames.contains(name.lowercased())
            if voiceStore.enroll(name: name, embedding: speaker.centroid, seconds: speaker.seconds, meetingConfirmed: first) != nil {
                enrolledNames.insert(name.lowercased())
            }
        }
        refreshSpeakerNames()
        writeTranscript()
        if let folder, oldLabel != name, let text = MeetingStore.readSummary(folder) {
            let rewritten = SpeakerRename.renameNames(in: text, from: oldLabel, to: name)
            if rewritten != text { try? MeetingStore.writeSummary(rewritten, in: folder, date: startedAt) }
        }
        namesChangedSinceSummary = true
        objectWillChange.send()
        didChange()
        if let folder { onSpeakerNamed?(name, folder) }
    }

    /// The naming flow offers "Regenerate summary" once a name was given after the summary was written (or without one).
    package var canRegenerateSummary: Bool {
        // Idle covers a closed bubble: Settings still lists the voices of the last meeting then.
        namesChangedSinceSummary && (phase == .done || phase == .idle) && folder != nil && regenerateSummaryOf != nil
    }

    /// Summarises the transcript, which already has the new names, again. The old summary stays as `summary.prev.md`.
    package func regenerateSummary() {
        guard canRegenerateSummary, !regeneratingSummary, let folder, let run = regenerateSummaryOf else { return }
        regeneratingSummary = true
        Task { [weak self] in
            let replaced = await run(folder)
            guard let self else { return }
            regeneratingSummary = false
            if replaced { namesChangedSinceSummary = false }
        }
    }

    /// "Ignore" and "Two people mixed": the voice stays "Speaker N" and is never stored.
    package func dismissSpeaker(_ id: Int, mixed: Bool) {
        speakerTable.dismiss(id, mixed: mixed)
        objectWillChange.send()
        didChange()
    }

    // MARK: Summary

    private func conclude() {
        // Left for the job host: no transcript or summary is made here, and the log gets the recording as it is.
        guard processingHere else {
            SyncFiles.shared?.scheduleMeetings(meetingsRoot)
            finishMeeting()
            return
        }
        // A last pass over the whole meeting, so a voice recognised late is named in the early chunks too.
        if !speakerTable.speakers.isEmpty {
            let remap = speakerTable.relink(store: voiceStore.candidates)
            for index in lines.indices {
                if let id = lines[index].speakerId, let to = remap[id] { lines[index].speakerId = to }
            }
            for (from, to) in remap { callTurns[to, default: []] += callTurns.removeValue(forKey: from) ?? [] }
            refreshSpeakerNames()
        }
        writeTranscript()
        // The finished transcript goes into the change log now, not at the next reload of the meeting list. A summary reloads it again.
        SyncFiles.shared?.scheduleMeetings(meetingsRoot)
        let config = meetingConfig()
        guard config.autoSummary, !lines.isEmpty else {
            finishMeeting()
            return
        }
        summarize(config)
    }

    /// The meeting is done: it has what it will get, so the launch sweep has nothing to finish.
    private func finishMeeting() {
        if let folder { MeetingUnfinished.clear(folder) }
        setPhase(.done)
    }

    /// Runs the chosen agent on the transcript and writes its answer to `summary.md`.
    package func summarize(_ config: Config.Meetings? = nil) {
        guard let folder else { return }
        let config = config ?? meetingConfig()
        lastSummaryRequest = (config.summaryAgent, config.summaryModel)
        namesChangedSinceSummary = false
        // The text is in the database, and there is no transcript.md while it is. A meeting with no text at all still ends, so the
        // phase never stays in `finishing`.
        guard let text = MeetingStore.readTranscript(folder), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            summary = .failed("The meeting has no transcript to summarise.")
            return finishMeeting()
        }
        summary = .running
        setPhase(.summarizing)
        guard let agent = findSummaryAgent(config.summaryAgent) else {
            return summaryFinished("", error: "The summary agent \"\(config.summaryAgent)\" is not available. Pick another in Settings → Meetings.")
        }
        let runner = Self.makeSummaryRunner(agent, spawner: spawner)
        summaryRunner = runner
        let turn = ACPTurn(prompt: Self.summaryPrompt(transcript: text, notes: MeetingNotes.read(folder), suggest: isRoom), preamble: nil, workspace: folder, resume: nil,
                           model: config.summaryModel, images: [], files: [])
        var answer = ""
        summaryTask = Task { [weak self] in
            await runner.runTurn(turn) { event in
                switch event {
                case .assistant(let chunk): answer += chunk
                case .finished(let error): self?.summaryFinished(answer, error: error)
                case .needsSignIn: self?.summaryFinished("", error: "\(agent.name) needs you to sign in. Open it in the chat once, then try again.")
                case .needsRuntime: self?.summaryFinished("", error: "\(agent.name) needs Node 22 or Bun. Open it in the chat once to set that up.")
                default: break
                }
            }
        }
        summaryTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            self?.summaryFinished("", error: "The agent did not answer within 10 minutes.")
        }
    }

    package static func makeSummaryRunner(_ agent: ACPAgent, spawner: ProcessSpawner) -> ACPBackend { MeetingSummary.makeRunner(agent, spawner: spawner) }

    package nonisolated static var summaryDecision: ApprovalDecision { MeetingSummary.decision }

    private func summaryFinished(_ answer: String, error: String?) {
        guard phase == .summarizing, let url = summaryURL else { return }
        summaryTimeout?.cancel()
        summaryTask?.cancel()
        summaryTask = nil
        summaryRunner?.cancel()
        summaryRunner?.shutdown()
        summaryRunner = nil
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error {
            summary = .failed(error)
        } else if text.isEmpty {
            summary = .failed("The agent returned no text.")
        } else {
            do {
                // A room meeting's answer ends with a suggested title and speaker names, which go to suggestions.json.
                let parsed = isRoom ? MeetingSuggestions.parse(text) : (summary: text, suggestions: MeetingSuggestions())
                let body = parsed.summary.isEmpty ? text : parsed.summary
                if let folder {
                    try MeetingStore.writeSummary(body + "\n", in: folder, date: startedAt)
                } else {
                    try (body + "\n").write(to: url, atomically: true, encoding: .utf8)
                }
                if isRoom, let folder {
                    let transcript = MeetingStore.readTranscript(folder) ?? ""
                    parsed.suggestions.limited(toTranscript: transcript).save(to: folder)
                }
                summary = .ready(url)
                summaryNotified.append(url.path)
                onSummaryReady?(url)
            } catch {
                summary = .failed("Could not write summary.md: \(error.localizedDescription)")
            }
        }
        finishMeeting()
    }

    package static func summaryPrompt(transcript: String, notes: String? = nil, suggest: Bool = false) -> String {
        MeetingSummary.prompt(transcript: transcript, notes: notes, suggest: suggest)
    }

    // MARK: After the meeting

    package func openTranscript() { openCopies([.transcript]) { files in files.first.map { self.openFile($0) } } }

    package func openSummary() { openCopies([.summary]) { files in files.first.map { self.openFile($0) } } }

    /// Attaches the transcript (and the summary, if there is one) to the current chat.
    package func openInChat() {
        openCopies([.transcript, .summary]) { files in
            if !files.isEmpty { self.onOpenInChat?(files) }
        }
    }

    /// Finds or writes the files off the main thread, then hands them to `done` on it.
    private func openCopies(_ kinds: [MeetingTextFiles.Kind], done: @escaping @MainActor ([URL]) -> Void) {
        guard let folder else { return }
        let directory = meetingTextDirectory
        Task.detached {
            let files = MeetingTextFiles.files(for: folder, kinds: kinds, into: directory)
            await MainActor.run { done(files) }
        }
    }

    // MARK: Plumbing

    private func sourceStopped(_ track: MeetingTrack, _ error: Error) {
        guard phase == .recording else { return }
        NSLog("ironpet: \(track.rawValue) audio stopped: \(error.localizedDescription)")
        notice = "\(track.rawValue == "Me" ? "The microphone" : appName) stopped sending audio: \(error.localizedDescription)"
        objectWillChange.send()
    }

    private func setPhase(_ next: Phase) {
        phase = next
        // The footprint at each phase, so the processing after a recording stops (final transcription, speakers, summary) shows in the log.
        GraphicsFootprint.mark("meeting.phase.\(next.rawValue)")
        didChange()
    }

    private func reset(keepStarting: Bool = false) {
        generation += 1
        if !keepStarting {
            startAttempt += 1
            isStarting = false
        }
        keyCache.forget()
        inFlight?.cancel()
        attemptTimer?.cancel()
        attemptTimer = nil
        timer?.invalidate()
        timer = nil
        rosterSampler?.stop()
        rosterSampler = nil
        callTimeline = SpeakerTimeline()
        currentSpeaker = nil
        callTurns = [:]
        summaryTimeout?.cancel()
        summaryTask?.cancel()
        summaryTask = nil
        summaryRunner?.cancel()
        summaryRunner?.shutdown()
        summaryRunner = nil
        for source in sources.values { source.stop() }
        recorders = [:]
        sources = [:]
        lines = []
        speakerTable = MeetingSpeakerTable()
        enrolledNames = []
        namesChangedSinceSummary = false
        jobs = []
        summary = .none
        folder = nil
        startedAt = nil
        appName = ""
        isRoom = false
        finalPass = false
        pumping = false
        tickCount = 0
        myLevels.reset()
        theirLevels.reset()
        lastSummaryRequest = nil
        summaryNotified = []
        notice = nil
    }
}
