import Foundation
import IronPetKit
import Observation
import os
import UIKit

/// The part of `UIApplication` that keeps the screen on. A fake in tests.
@MainActor
protocol IdleTimerControl: AnyObject {
    var isIdleTimerDisabled: Bool { get set }
}

extension UIApplication: IdleTimerControl {}

/// Keeps the screen awake while a voice message is recorded or a reply is read aloud, and puts the idle timer back to the value it
/// had before, not to false.
@MainActor
final class ScreenAwake {
    private let injected: (any IdleTimerControl)?
    private var previous: Bool?

    /// `app` is nil in the app. `UIApplication.shared` is read at each call, because `PhoneCore` builds the voice model before UIKit
    /// has made the application object, and an early read held a nil that crashed the first tap on the mic (#928).
    init(app: (any IdleTimerControl)? = nil) { injected = app }

    /// Where the app's timer comes from when none was injected. A test replaces it to see when it is first read.
    nonisolated(unsafe) static var application: @MainActor () -> any IdleTimerControl = { UIApplication.shared }

    private var app: any IdleTimerControl { injected ?? Self.application() }

    func set(_ awake: Bool) {
        if awake {
            guard previous == nil else { return }
            previous = app.isIdleTimerDisabled
            app.isIdleTimerDisabled = true
        } else if let value = previous {
            previous = nil
            app.isIdleTimerDisabled = value
        }
    }
}

/// The first answer of two, the call that started or the timeout, and no other.
@MainActor
private final class CallStartRace {
    var done: CheckedContinuation<Bool, Never>?
    /// Why the race ended without the first answer, for the log.
    var note: String?

    func finish(_ started: Bool) {
        done?.resume(returning: started)
        done = nil
    }
}

/// A microphone that runs between two turns of a call and drops what it hears. Audio input keeps the app running in the background.
@MainActor
private final class KeepAliveMic {
    let source: any MicSource
    var starting: Task<Void, Never>?

    init(source: any MicSource) { self.source = source }
}

/// The phone's side of the voice socket: the mic button, the transcript it gets back, and the spoken replies.
///
/// A tap on the mic streams audio to the Mac. A second tap ends the stream, and the Mac answers with the text. In voice mode the Mac
/// also sends the audio of the summary of each reply, and `ReplyPlayer` plays it. Outside voice mode a reply is read only when its
/// speaker button asks. A tap on the mic, typing or ending voice mode cuts the reply: the player stops first, then the Mac is told
/// to stop making the rest.
@MainActor @Observable
final class VoiceModel {
    enum State: Equatable {
        case idle
        case recording
        /// The stream ended and the Mac is turning it into text.
        case transcribing
    }

    static let sendKey = "voice.sendAtOnce"
    /// What the UI shows while the speech model loads on the phone.
    static let loadingLabel = "Loading the voice model…"

    private(set) var state: State = .idle { didSet { updateScreenAwake(); if state != oldValue { voiceActivityChanged(); publishActivity() } } }
    var errorMessage: String?
    /// True while the speech models of this phone load. The recording and the text wait for it, and the transcribe timer starts after it.
    private(set) var modelLoading = false
    /// The line the UI shows above the composer while the user waits for the model, nil otherwise. Loading in the background shows nothing.
    var loadingLabel: String? {
        guard modelLoading, state != .idle else { return nil }
        return preparing?() == true ? Self.preparingLabel : Self.loadingLabel
    }
    /// What the UI shows when a dictation comes back with no text.
    static let nothingHeard = "No speech was recognized. Check the speech model in Settings and try again."
    /// What the UI shows while Whisper loads for the first time on this device, when Core ML compiles it.
    static let preparingLabel = "Preparing Whisper for this device…"
    /// True while the speech model on the phone is preparing. Nil when a computer does the speech.
    @ObservationIgnored var preparing: (@MainActor () -> Bool)?
    /// True when `errorMessage` is about microphone permission, so the view offers a way to the Settings app.
    var needsSettings: Bool { errorMessage == MicError.denied.errorDescription }
    /// Whether a dictated message is sent at once instead of landing in the composer.
    var sendAtOnce: Bool {
        didSet { defaults.set(sendAtOnce, forKey: Self.sendKey) }
    }
    /// True from the voice mode tap until the user turns it off. The phone ends each message itself after a pause. Silence only ends
    /// the turn: listening starts again. A message sent, or a reply that finishes, brings it back to listening.
    private(set) var voiceModeOn = false {
        didSet {
            if voiceModeOn != oldValue {
                connectionLog(voiceModeOn ? "voice mode on" : "voice mode off")
                onVoiceModeChange?(voiceModeOn); voiceActivityChanged(); publishActivity()
            }
        }
    }
    /// Called when voice mode turns on or off, so the Live Activity that shows it follows.
    @ObservationIgnored var onVoiceModeChange: ((Bool) -> Void)?
    /// Why the last start did not listen. Nil after a start that worked. `VoiceLaunch` turns it into the message the system shows.
    @ObservationIgnored private(set) var startFailure: VoiceStartFailure?
    /// True while the call is muted from the system or AirPods. No audio is sent and the turn detector waits.
    private(set) var muted = false { didSet { if muted != oldValue { publishActivity() } } }
    /// The pause after speech that ends a voice mode message. Seconds. Shared default with the Mac, `voiceMode.endPauseSeconds`.
    @ObservationIgnored var endPause: TimeInterval = VoiceTurnDetector.defaultEndPause
    /// Seconds with nothing said before voice mode ends. Shared default with the Mac, `voiceMode.silenceSeconds`.
    @ObservationIgnored var silence: TimeInterval = VoiceTurnDetector.defaultSilence
    /// Decides on device when a voice mode message is over. Nil outside voice mode.
    @ObservationIgnored private var turn: VoiceTurnDetector?
    /// When the running recording began. The recording bar counts from it.
    private(set) var startedAt: Date?
    /// Loudness of the running recording, drawn by the waveform. A reference type, so drawing never re-renders the chat.
    @ObservationIgnored let levels = LevelBuffer()
    /// True while a reply plays or arrives.
    private(set) var speaking = false {
        didSet {
            updateScreenAwake()
            if speaking != oldValue { voiceActivityChanged(); publishActivity() }
            // The reply is read out, so the next turn starts.
            if oldValue, !speaking {
                endHold()
                resumeVoiceMode()
            }
            if !oldValue, speaking { listenOverReply() }
        }
    }
    /// The id of the chat message that plays or arrives, so its speaker button shows Stop.
    private(set) var readingItem: String?

    /// The text of a finished dictation. The chat puts it in the composer when the mode was `draft`.
    @ObservationIgnored var onTranscript: (String, VoiceMode) -> Void = { _, _ in }

    /// What happens to a voice message sent at once, by the id of its stream. The chat draws it as a pending message.
    enum SendEvent: Equatable {
        /// Stop was tapped. The audio is on its way and the text is not known yet. With `carry` the phone sends the text itself, with
        /// the attachments of the composer, so the message holds them from now on.
        case started(id: String, carry: Bool)
        /// The text of a recording the phone sends itself (`carry`). Nothing is in the chat yet.
        case text(id: String, text: String)
        /// The Mac could not be reached while recording or at Stop. The audio waits on the phone.
        case offline(id: String, audio: Data)
        case transcribed(id: String, text: String)
        /// The upload failed, the Mac refused it or did not answer in time. `resend` sends the same audio again.
        case failed(id: String, reason: String)
        /// The Mac heard no speech, so nothing is sent.
        case discarded(id: String)
        /// The connection closed after the Mac had the text and before the message showed in the chat. The chat sends it again with the
        /// same id, so the Mac makes it once, and the message shows as waiting, not as failed.
        case lost(id: String)
    }
    @ObservationIgnored var onSend: (SendEvent) -> Void = { _ in }
    /// True when the composer holds typed text, attachments or a reply quote. A voice message sent at once then carries them, so the phone sends it itself.
    @ObservationIgnored var hasComposerContent: () -> Bool = { false }
    /// True when an earlier message waits to be sent. A voice message recorded now goes behind it, so the Mac sees them in order.
    @ObservationIgnored var hasEarlierMessages: () -> Bool = { false }
    /// The recording as raw PCM, kept to save it when the Mac cannot be reached.
    @ObservationIgnored private var recordedPCM = Data()
    /// True while voice mode records without the Mac and tries to reach it again. The Live Activity says "Connecting to your Mac".
    private(set) var connecting = false { didSet { if connecting != oldValue { publishActivity() } } }
    /// True after a voice mode gave up reconnecting. The message waits on the phone. Cleared when voice mode starts again.
    @ObservationIgnored private(set) var connectFailed = false
    /// Called with the new Live Activity content each time it changes. The caller throttles the level.
    @ObservationIgnored var onActivity: ((VoiceListeningAttributes.ContentState) -> Void)?
    /// The text of a reply by its id, for the preview in the Live Activity.
    @ObservationIgnored var replyText: (String) -> String? = { _ in nil }
    /// The message is sent and no reply has started.
    @ObservationIgnored private var waitingForReply = false { didSet { if waitingForReply != oldValue { publishActivity() } } }
    @ObservationIgnored private var lastLevel: Float = 0
    @ObservationIgnored private var lastActivity: VoiceListeningAttributes.ContentState?
    /// Why voice mode ended on its own. Nil while it runs and after a stop the user asked for.
    @ObservationIgnored private var endReason: String?
    /// The reason the last message was dropped, or the notice that the Mac is not reached yet. Voice mode shows it while it listens again,
    /// until a message goes through.
    @ObservationIgnored private var voiceNotice: String?
    @ObservationIgnored private var reconnecting: Task<Void, Never>?
    /// When the reconnecting began. It survives the silence that restarts a recording, so the timeout counts from the first failure.
    @ObservationIgnored private var connectingSince: ContinuousClock.Instant?
    /// The Mac could not be reached since this recording began. The mic keeps recording and nothing more is sent.
    @ObservationIgnored private var offline = false
    /// A reply plays while the mic listens: the audio waits here, not on the Mac, until the user is loud enough to cut in.
    @ObservationIgnored private var holding = false
    /// The last half second of audio while holding, sent first when the user cuts in so their first words are not lost.
    @ObservationIgnored private var lead = Data()
    @ObservationIgnored private var beginning = false
    private static let leadBytes = VoiceWire.sampleRate * MemoryLayout<Int16>.size / 2
    /// True for a recording the phone sends itself: the Mac only transcribes it.
    @ObservationIgnored private var carry = false
    /// A saved recording whose text the app waits for.
    /// Streams the phone sends itself, so `resend` asks the Mac only for the text.
    @ObservationIgnored private var carried: Set<String> = []
    @ObservationIgnored private var savedWaiter: CheckedContinuation<SavedTranscript, Never>?

    /// Loads the speech models and returns when they are loaded or cannot be. Nil when a computer does the speech. Calls share one load.
    @ObservationIgnored var warmUp: (@MainActor () async -> Void)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Keeps the app and the loaded model alive in the background after a voice message. Nil when a computer does the speech.
    @ObservationIgnored var keepReady: VoiceKeepAlive?
    @ObservationIgnored var keepReadySetting: () -> KeepVoiceReady = { .off }
    @ObservationIgnored private var keepReadyTail: Task<Void, Never>?

    @ObservationIgnored let player: ReplyPlayer
    @ObservationIgnored private let screen: ScreenAwake
    @ObservationIgnored private let openChannel: () -> any VoiceChannel
    @ObservationIgnored private let makeMic: () -> any MicSource
    /// The call voice mode runs in. Nil outside the app (tests), in demo mode, with `DebugVoice` and where there are no calls.
    @ObservationIgnored private let call: (any VoiceCallControlling)?
    /// True while this model's call runs.
    @ObservationIgnored private var callOn = false
    /// The system ended the call before voice mode was on, while the microphone started.
    @ObservationIgnored private var hungUpEarly = false
    /// How long the system has to activate the call's audio session before voice mode runs without a call.
    static var callTimeout: Duration = .seconds(5)
    /// How long a later turn of a call waits before it tries a microphone that did not start once more.
    static var micRetryDelay: Duration = .milliseconds(300)
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var channel: (any VoiceChannel)?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var mic: (any MicSource)?
    @ObservationIgnored private var pump: Task<VoiceFramer, Never>?
    @ObservationIgnored private var streamID: String?
    @ObservationIgnored private var streamMode: VoiceMode = .draft
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var announcedReply: String?
    /// The frames of a recording sent at once, by stream id, kept until the Mac has the text so `resend` can send them again.
    @ObservationIgnored private var retained: [String: [Data]] = [:]
    @ObservationIgnored private var recorded: [Data] = []
    /// Streams whose text is known and whose message the Mac is still putting in the chat. An error for one fails its pending message.
    @ObservationIgnored private var awaitingChat: Set<String> = []
    /// The message a speaker button asked for, until its first clip or its end arrives.
    @ObservationIgnored private var pendingRead: String?
    @ObservationIgnored private var readTimeout: Task<Void, Never>?

    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-launch")
    private static let connectionLogger = Logger(subsystem: "com.ironpet.remote", category: "voice-connection")

    /// Where the connection events of voice mode go: the socket opening, dropping with its reason, and each reconnect. Never holds a
    /// transcript or reply text. A test replaces it to read the events.
    @ObservationIgnored var connectionLog: (String) -> Void = { VoiceModel.connectionLogger.info("\($0, privacy: .public)") }

    /// The chat as the voice mode replay needs it: whether a turn runs, and the ids of the assistant messages after the user's last one.
    /// It reloads the chat first. The default has no chat.
    @ObservationIgnored var missedReplies: () async -> (running: Bool, ids: [String]) = { (false, []) }
    /// A reply was playing or awaited when the socket dropped, so the next reconnect reads it aloud.
    @ObservationIgnored private var missedPending = false
    /// True from the reconnect that follows a missed reply until the replay ends. Replies the phone did not ask for are ignored then.
    @ObservationIgnored private var replayPending = false
    /// The reply the replay asked the Mac for and has not heard the end of.
    @ObservationIgnored private var replaying: String?
    /// The replies the replay has yet to ask for, in chat order.
    @ObservationIgnored private var replayIDs: [String] = []
    /// What a connection loss during the replay left unspoken. The next replay reads these and does not ask the chat.
    @ObservationIgnored private var replayRemaining: [String]?
    @ObservationIgnored private var replayTask: Task<Void, Never>?
    /// How long the replay waits for a running turn to end before it gives up.
    static var replayTimeout: Duration = .seconds(300)

    /// The microphone that keeps the app running while the phone waits for a reply, with every buffer dropped.
    @ObservationIgnored private var keepAlive: KeepAliveMic?
    @ObservationIgnored private var pinger: Task<Void, Never>?
    /// The wait between two pings of the voice socket while voice mode is on.
    static var pingInterval: Duration = .seconds(15)
    /// How long the Mac has to answer a ping before the phone drops the socket.
    static var pongTimeout: Duration = .seconds(10)

    /// How long the Mac has to start a reply that a speaker button asked for. An older Mac never answers.
    static var readTimeout: Duration = .seconds(20)
    /// How long voice mode keeps recording and reconnecting to the Mac before it saves the message and says it could not connect.
    static var reconnectTimeout: Duration = .seconds(45)
    /// The wait between two tries to reach the Mac.
    static var reconnectInterval: Duration = .seconds(2)
    /// How long the Mac has to answer a finished recording with its text before the phone gives up.
    static var transcribeTimeout: Duration = .seconds(30)

    init(player: ReplyPlayer, defaults: UserDefaults = .standard, openChannel: @escaping () -> any VoiceChannel, makeMic: @escaping () -> any MicSource, idleTimer: (any IdleTimerControl)? = nil,
         call: (any VoiceCallControlling)? = nil) {
        self.player = player
        self.call = call
        screen = ScreenAwake(app: idleTimer)
        self.defaults = defaults
        self.openChannel = openChannel
        self.makeMic = makeMic
        sendAtOnce = defaults.bool(forKey: Self.sendKey)
        player.onChange = { [weak self] in
            self?.speaking = self?.player.isBusy ?? false
            self?.readingItem = self?.player.current
        }
        // A clip that failed drops the rest of its reply on the phone, so the Mac stops producing it too.
        player.onError = { [weak self] message in
            self?.errorMessage = message
            Task { await self?.send(.ttsStop) }
        }
    }

    /// What the Live Activity shows now. `VoiceActivityMapping` is the one place that turns the voice state into it.
    var activitySnapshot: VoiceActivitySnapshot {
        VoiceActivitySnapshot(voiceModeOn: voiceModeOn, recording: state == .recording, hearing: turn?.hasSpeech == true,
                              transcribing: state == .transcribing, connecting: connecting, speaking: speaking,
                              waitingForReply: waitingForReply, muted: muted, level: lastLevel,
                              replyText: (readingItem ?? announcedReply).flatMap(replyText), reason: endReason)
    }

    private func publishActivity() {
        let content = VoiceActivityMapping.content(activitySnapshot)
        guard content != lastActivity else { return }
        lastActivity = content
        onActivity?(content)
    }

    /// The screen stays on while the mic records and while a reply plays or arrives. Waiting for the text does not need it.
    private func updateScreenAwake() { screen.set(state == .recording || speaking) }

    /// Closes the socket and the mic. Call when the tabs go away.
    func stop() {
        mic?.stop()
        mic = nil
        pump?.cancel()
        pump = nil
        player.stop()
        listener?.cancel()
        listener = nil
        channel?.close()
        channel = nil
        endVoiceMode()
        state = .idle
    }

    // MARK: Speech model

    /// A recording takes the audio session, so the muted engine steps aside. When the voice message, voice mode and the reply are all
    /// over, the engine runs for the time the user chose.
    private func voiceActivityChanged() {
        guard let keepReady else { return }
        // Each call waits for the one before, so a start and an end reach the engine in the order they happened.
        let previous = keepReadyTail
        if state == .recording {
            keepReadyTail = Task { await previous?.value; await keepReady.voiceActivityStarted() }
        } else if state == .idle, !voiceModeOn, !speaking {
            let keep = keepReadySetting()
            keepReadyTail = Task { await previous?.value; await keepReady.voiceActivityEnded(keep: keep) }
        }
    }

    /// Starts loading the speech models, at low priority and off the main actor. Does nothing while a load runs. After one finished it
    /// asks again, and the models answer at once when they are loaded, so an app that was active before the download still loads.
    func warmModels() {
        // A request from the Action button is starting the microphone. The model load (CoreML compile) would compete with it, and the
        // system ends the process when the intent returns before the recording runs (#964). The next scene change asks again.
        guard let warmUp, loadTask == nil, LaunchGate.shared.isIdle else { return }
        modelLoading = true
        loadTask = Task(priority: .utility) { [weak self] in
            await warmUp()
            self?.modelLoading = false
            self?.loadTask = nil
        }
    }

    /// Returns when no model load runs.
    private func waitForModels() async { await loadTask?.value }

    // MARK: Microphone

    /// Starts a recording, or ends the one that runs.
    func micTapped() async {
        warmModels()
        switch state {
        case .idle: await beginRecording()
        case .recording: await endRecording()
        case .transcribing: break
        }
    }

    /// Starts voice mode, or ends it without sending anything when it runs. The message is sent when the phone hears the pause.
    func voiceModeTapped() async {
        warmModels()
        switch state {
        case .idle: await beginRecording(voiceMode: true)
        default:
            guard voiceModeOn else { return }
            await turnOffVoiceMode()
        }
    }

    /// Turned off while listening, while the message uploads or while the reply plays: nothing partial is sent.
    private func turnOffVoiceMode() async {
        if state == .recording { await cancelRecording() } else { endVoiceMode() }
        // Whatever the Mac is still making for this voice mode stops with it.
        await stopSpeaking()
        try? await channel?.send(text: VoiceClientMessage.ttsEnable(false).json)
    }

    // MARK: Call

    /// Asks for the call and waits for its audio session. A refused call, a timeout or no controller leaves voice mode as it was
    /// before calls: it runs without one.
    private func startCall() async {
        guard let call else { return }
        call.onEndedBySystem = { [weak self] in Task { @MainActor in await self?.callEndedBySystem() } }
        call.onMuteChanged = { [weak self] muted in Task { @MainActor in self?.muted = muted } }
        muted = false
        hungUpEarly = false
        if call.isActive { Self.logger.error("a call is already active while this model starts one: another voice model shares it") }
        let timeout = Self.callTimeout
        // Not a task group: a call that never activates would hold the group open past the timeout.
        let race = CallStartRace()
        let started = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            race.done = done
            Task { @MainActor in
                do { try await call.start(); race.finish(true) } catch {
                    Self.logger.error("the call did not start: \(error.localizedDescription, privacy: .public)")
                    race.finish(false)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                race.finish(false)
            }
        }
        if started {
            callOn = true
        } else {
            Self.logger.error("voice mode runs without a call: it did not start in time or was refused")
            call.end()
            call.onEndedBySystem = nil
            call.onMuteChanged = nil
        }
    }

    /// Ends the call after voice mode ended. Does nothing without a call, so every end path sends one end request at most.
    private func endCall() {
        muted = false
        guard callOn, let call else { return }
        callOn = false
        call.onEndedBySystem = nil
        call.onMuteChanged = nil
        call.end()
    }

    /// Hang up from the lock screen, AirPods, the Dynamic Island or Control Center, or a real incoming call. The system ended the call
    /// already, so voice mode ends the way the waveform button ends it.
    private func callEndedBySystem() async {
        guard callOn else { return }
        callOn = false
        call?.onEndedBySystem = nil
        call?.onMuteChanged = nil
        muted = false
        guard voiceModeOn else { return hungUpEarly = true }
        await turnOffVoiceMode()
    }

    /// Starts voice mode for the Action button and Shortcuts. Does nothing when it already runs. True when the phone listens.
    /// Without the Mac it listens anyway and reconnects in the background, see `beginReconnect`.
    func startVoiceMode() async -> Bool {
        // Already on: a press must not cut the reply that plays or restart a message that uploads.
        if voiceModeOn { return true }
        if state == .idle { await beginRecording(voiceMode: true) }
        return voiceModeOn
    }

    /// Listens again when voice mode is on and nothing else holds the mic.
    private func resumeVoiceMode() {
        guard voiceModeOn, state == .idle, !speaking else { return }
        Task { await beginRecording(voiceMode: true) }
    }

    /// Drops a recording without sending it.
    func cancelRecording(keepVoiceMode: Bool = false) async {
        guard state == .recording else { return }
        if keepVoiceMode { turn = nil; stopReconnecting(keepDeadline: true) } else { endVoiceMode() }
        mic?.stop()
        mic = nil
        pump?.cancel()
        pump = nil
        let id = streamID
        streamID = nil
        state = .idle
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let id { await send(.cancel(id: id)) }
    }

    private func endVoiceMode(reason: String? = nil) {
        if voiceModeOn { Self.logger.info("voice mode ended: \(reason ?? "stopped by the user or the system", privacy: .public)") }
        endReason = reason
        waitingForReply = false
        voiceModeOn = false
        turn = nil
        stopReconnecting(keepDeadline: false)
        pinger?.cancel()
        pinger = nil
        cancelReplay()
        missedPending = false
        replayRemaining = nil
        _ = releaseKeepAlive()
        endCall()
    }

    // MARK: Reconnecting

    static let notReachedNotice = "Could not reach the Mac yet. Voice mode keeps listening and keeping your messages, and sends them when the Mac is back."

    /// The Mac does not answer while voice mode runs. The phone tries again until it does, however long that takes, and says so once
    /// after `reconnectTimeout`. Voice mode stays on, and a message that ends meanwhile waits in the chat's outbox.
    private func beginReconnect() {
        guard reconnecting == nil, voiceModeOn else { return }
        let clock = ContinuousClock()
        let since = connectingSince ?? clock.now
        connectingSince = since
        if !connecting { connecting = true }
        reconnecting = Task { [weak self] in
            var said = false
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                attempt += 1
                connectionLog("reconnect attempt \(attempt)")
                if await reconnect() {
                    if voiceModeOn {
                        connectionLog("reconnected after \(since.duration(to: clock.now).components.seconds) s, attempt \(attempt)")
                        replayMissed()
                    }
                    return
                }
                if !said, clock.now >= since.advanced(by: Self.reconnectTimeout) {
                    said = true
                    notReached()
                }
                try? await Task.sleep(for: Self.reconnectInterval)
            }
        }
    }

    private func notReached() {
        connectFailed = true
        voiceNotice = Self.notReachedNotice
        errorMessage = Self.notReachedNotice
    }

    private func stopReconnecting(keepDeadline: Bool) {
        reconnecting?.cancel()
        reconnecting = nil
        if !keepDeadline { connectingSince = nil }
        if connecting { connecting = false }
    }

    /// One try on a new socket: the spoken-reply setting first, then the start and the audio so far of a recording that waits. True
    /// when the Mac answered. No await sits between the last frame and `offline = false`, so the pump sends the next frame on the new socket.
    private func reconnect() async -> Bool {
        guard voiceModeOn else { return true }
        dropChannel()
        guard let fresh = ensureChannel() else { return false }
        let id = streamID
        let replay = state == .recording && offline && id != nil
        do {
            try await fresh.send(text: VoiceClientMessage.ttsEnable(voiceModeOn).json)
            if replay, let id {
                try await fresh.send(text: VoiceClientMessage.start(id: id, mode: carry ? .draft : streamMode).json)
                var sent = 0
                while sent < recorded.count {
                    try await fresh.send(binary: recorded[sent])
                    sent += 1
                }
            }
        } catch {
            return false
        }
        guard channel === fresh else { return false }
        if replay, streamID != id || state != .recording, let id {
            // The message ended while the audio went out, and it waits in the outbox now. The Mac drops the half stream.
            try? await fresh.send(text: VoiceClientMessage.cancel(id: id).json)
        }
        offline = false
        reconnecting = nil
        connectingSince = nil
        if connecting { connecting = false }
        if connectFailed {
            connectFailed = false
            if voiceNotice == Self.notReachedNotice { voiceNotice = nil }
            if errorMessage == Self.notReachedNotice { errorMessage = nil }
        }
        return true
    }

    /// The connection dropped while voice mode is on. Voice mode stays on: what was said is kept, the phone listens again, and it
    /// reconnects in the background.
    private func connectionLost() {
        finishSaved(.unreachable)
        // The Mac had these texts and was putting them in the chat. The chat sends them again, and the Mac makes each message once.
        for id in awaitingChat { onSend(.lost(id: id)) }
        awaitingChat = []
        // A reply the phone waited for, or one that played, may have been cut. The reconnect reads out what the chat shows.
        if waitingForReply || player.isBusy || pendingRead != nil { missedPending = true }
        if replayPending {
            // A replay still waiting for a running turn has no list yet, and the next one asks the chat again.
            let rest = (replaying.map { [$0] } ?? []) + replayIDs
            if !rest.isEmpty { replayRemaining = rest }
            missedPending = true
            cancelReplay()
        }
        if player.isBusy || pendingRead != nil {
            pendingRead = nil
            readTimeout?.cancel()
            player.stop()
        }
        offline = true
        if state == .transcribing, streamMode == .send, let id = streamID, savedWaiter == nil { saveOffline(id) }
        beginReconnect()
        resumeVoiceMode()
    }

    /// A reply starts to play. In voice mode the mic listens under it, so the user can cut in. Someone already mid-message has the floor,
    /// and the reply stops.
    private func listenOverReply() {
        guard voiceModeOn else { return }
        switch state {
        case .idle:
            guard !beginning else { return }
            Task { await beginRecording(voiceMode: true, holdForBargeIn: true) }
        case .recording:
            guard var detector = turn else { return }
            if detector.hasSpeech {
                Task { await stopSpeaking() }
            } else {
                detector.playback = true
                turn = detector
                holding = true
                lead = Data()
            }
        case .transcribing:
            break
        }
    }

    /// The reply ended with nobody cutting in. What the mic held was the reply's own tail.
    private func endHold() {
        // After a barge-in `holding` is already off and the pump has yet to send `lead`: leave it.
        if holding {
            holding = false
            lead = Data()
        }
        turn?.playback = false
    }

    /// The user spoke over the reply. It stops on the phone and on the Mac, and the audio held so far goes out first.
    private func bargedIn() async {
        holding = false
        await stopSpeaking()
    }

    private func beginRecording(voiceMode: Bool = false, holdForBargeIn: Bool = false) async {
        errorMessage = voiceModeOn ? voiceNotice : nil
        startFailure = nil
        beginning = true
        defer { beginning = false }
        // The reply stops here, on the phone, before the Mac hears about it. Voice mode that listens under a reply lets it play.
        if !holdForBargeIn { await stopSpeaking() }
        guard var channel = ensureChannel() else {
            startFailure = .macUnreachable
            return
        }
        // The muted engine of "Keep voice ready" stops before the call is requested: it holds the session the call needs.
        if voiceMode, !voiceModeOn { await stopKeepReady() }
        // One call for the whole voice mode: the turns after the first find it open. The mic opens only after the system activated it.
        if voiceMode, !voiceModeOn, call != nil, !callOn { await startCall() }
        // A later turn of a call tries a microphone that did not start once more, before voice mode ends.
        await releaseKeepAlive()?.value
        let started = await startMic(retrying: voiceMode && voiceModeOn && callOn && !holdForBargeIn)
        guard let started else { return }
        let source: any MicSource
        let audio: AsyncStream<Data>
        switch started {
        case .success(let ready): (source, audio) = ready
        case .failure(let error):
            if holdForBargeIn, voiceModeOn {
                // The reply plays on, and the turn after it listens as any other.
                Self.logger.error("the microphone under the reply did not start, the reply plays on: \(error.localizedDescription, privacy: .public)")
                if !speaking { resumeVoiceMode() }
                return
            }
            Self.logger.error("the microphone did not start: \(error.localizedDescription, privacy: .public)")
            switch error {
            case MicError.denied: startFailure = .microphoneDenied
            case MicError.busy: startFailure = .microphoneBusy
            case MicError.interrupted: startFailure = .microphoneInterrupted
            case MicError.unavailable(let reason): startFailure = .microphoneUnavailable(reason)
            default: startFailure = .microphoneUnavailable(error.localizedDescription)
            }
            errorMessage = error.localizedDescription
            hungUpEarly = false
            // Listening is impossible, so voice mode ends and the message names the reason.
            if voiceModeOn { endVoiceMode(reason: error.localizedDescription) } else { endCall() }
            return
        }
        // The system hung up while the microphone started. Voice mode never began, so nothing listens without its call.
        if hungUpEarly {
            hungUpEarly = false
            source.stop()
            return
        }
        source.onFailure = { [weak self, weak source] reason in
            Task { @MainActor in
                guard let self, let source else { return }
                await self.micDied(source, reason)
            }
        }
        source.onInterrupted = { [weak self, weak source] reason in
            Task { @MainActor in
                guard let self, let source else { return }
                await self.micInterrupted(source, reason)
            }
        }
        let id = UUID().uuidString.lowercased()
        mic = source
        streamID = id
        streamMode = sendAtOnce || voiceMode ? .send : .draft
        if voiceMode { endReason = nil }
        voiceModeOn = voiceMode
        if voiceMode { startPinging() }
        turn = voiceMode ? VoiceTurnDetector(endPause: endPause, silence: silence) : nil
        holding = holdForBargeIn && voiceMode
        turn?.playback = holding
        lead = Data()
        // With content in the composer the phone sends the message itself, so the Mac only turns the audio into text.
        carry = streamMode == .send && hasComposerContent()
        offline = false
        recorded = []
        recordedPCM = Data()
        state = .recording
        startMetering()
        // The Mac hears a message sent at once as a transcript to send (`send`), or as a plain transcript the phone sends (`draft`).
        let wireMode: VoiceMode = carry ? .draft : streamMode
        let startMessage = VoiceClientMessage.start(id: id, mode: wireMode).json
        // The Mac reads the reply to this message aloud only in voice mode. It keeps the last value, so every recording sends one.
        try? await channel.send(text: VoiceClientMessage.ttsEnable(voiceMode).json)
        do { try await channel.send(text: startMessage) } catch {
            if streamMode != .send {
                fail("The Mac is not reachable.")
                return
            }
            // A message sent at once keeps recording without the Mac. Voice mode also reconnects, and the message waits on the phone.
            Self.logger.error("the voice socket failed, recording without the Mac: \(error.localizedDescription, privacy: .public)")
            offline = true
            beginReconnect()
        }
        let levels = levels
        let active = channel
        pump = Task { [weak self] in
            var framer = VoiceFramer()
            for await pcm in audio {
                // Muted from the system: nothing is sent and the detector waits, so the silence does not end the turn.
                if self?.muted == true { continue }
                let level = Self.level(of: pcm)
                levels.record(level)
                self?.listen(level: level, samples: pcm.count / MemoryLayout<Int16>.size)
                // Held audio is the reply's echo until the user cuts in. Only the last half second is kept.
                if self?.holding == true {
                    self?.hold(pcm)
                    continue
                }
                let pcm = (self?.takeLead() ?? Data()) + pcm
                self?.recordedPCM.append(pcm)
                for frame in framer.append(pcm) {
                    self?.recorded.append(frame)
                    guard self?.offline != true else { continue }
                    // A reconnect replaces the socket, so the frame goes to the one that is open now.
                    do { try await (self?.channel ?? active).send(binary: frame) } catch {
                        guard self?.streamMode == .send else { self?.fail("The Mac is not reachable."); return framer }
                        self?.offline = true
                        self?.beginReconnect()
                    }
                }
            }
            return framer
        }
    }

    /// Stops the muted engine of "Keep voice ready" and waits until it has stopped.
    private func stopKeepReady() async {
        guard let keepReady else { return }
        let previous = keepReadyTail
        let stop = Task { await previous?.value; await keepReady.voiceActivityStarted() }
        keepReadyTail = stop
        await stop.value
    }

    /// Builds a microphone and starts it. With `retrying` a failed start is tried once more on a new microphone after `micRetryDelay`,
    /// unless the permission is denied. Nil when voice mode was turned off during the wait, so nothing more happens.
    private func startMic(retrying: Bool) async -> Result<(any MicSource, AsyncStream<Data>), Error>? {
        let first = makeMic()
        do { return .success((first, try await first.start())) } catch {
            if case MicError.denied = error { return .failure(error) }
            guard retrying else { return .failure(error) }
            Self.logger.error("the microphone did not start, trying once more: \(error.localizedDescription, privacy: .public)")
            try? await Task.sleep(for: Self.micRetryDelay)
            guard voiceModeOn, callOn else { return nil }
            let second = makeMic()
            do { return .success((second, try await second.start())) } catch { return .failure(error) }
        }
    }

    private func hold(_ pcm: Data) {
        lead.append(pcm)
        if lead.count > Self.leadBytes { lead = Data(lead.suffix(Self.leadBytes)) }
    }

    private func takeLead() -> Data {
        defer { lead = Data() }
        return lead
    }

    /// Feeds voice mode's detector. A pause after speech sends the message. Silence from the start ends voice mode and drops the stream.
    private func listen(level: Float, samples: Int) {
        guard voiceModeOn, state == .recording, var detector = turn else { return }
        let action = detector.feed(level: level, duration: Double(samples) / Double(VoiceWire.sampleRate))
        turn = detector
        lastLevel = level
        publishActivity()
        switch action {
        case .endMessage: Task { await endRecording() }
        case .bargeIn: Task { await bargedIn() }
        case .giveUp:
            // Silence ends the turn, not voice mode: the stream is dropped and a new one starts.
            Task {
                await cancelRecording(keepVoiceMode: true)
                resumeVoiceMode()
            }
        case nil: break
        }
    }

    /// Hands the recording to the chat, which keeps it until the Mac is back.
    private func saveOffline(_ id: String) {
        let audio = recordedPCM
        recordedPCM = Data()
        retained[id] = nil
        carried.remove(id)
        streamID = nil
        state = .idle
        // Voice mode keeps trying to reach the Mac, and the next recording starts without it.
        if !voiceModeOn { offline = false }
        onSend(.offline(id: id, audio: audio))
    }

    /// Resets the waveform and ticks it 25 times a second until the recording ends.
    private func startMetering() {
        levels.reset()
        startedAt = Date()
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled, self?.state == .recording {
                self?.levels.tick()
                try? await Task.sleep(for: .seconds(LevelBuffer.tickInterval))
            }
        }
    }

    /// The loudest sample of a 16-bit little-endian PCM chunk, 0...1. A square root lifts quiet speech so the bars are visible.
    nonisolated static func level(of pcm: Data) -> Float {
        var peak: Int32 = 0
        pcm.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) { peak = max(peak, abs(Int32(Int16(littleEndian: sample)))) }
        }
        return min(1, (Float(peak) / Float(Int16.max)).squareRoot())
    }

    /// The microphone stopped on its own while recording. The Mac is told to drop the stream and the user sees why.
    private func micDied(_ source: any MicSource, _ reason: String) async {
        guard mic === source, state == .recording else { return }
        if holding || turn?.playback == true { return await dropBargeInRecording(reason) }
        let id = streamID
        fail(reason, endsVoiceMode: true)
        if let id { await send(.cancel(id: id)) }
    }

    /// The microphone that listens under a reply stopped. Nothing was said yet, so the recording is dropped and the reply plays on.
    /// Voice mode and the call stay, and the turn after the reply starts a new recording.
    private func dropBargeInRecording(_ reason: String) async {
        Self.logger.error("the recording under the reply was dropped, the reply plays on: \(reason, privacy: .public)")
        let id = streamID
        mic?.stop()
        mic = nil
        pump?.cancel()
        pump = nil
        streamID = nil
        holding = false
        lead = Data()
        turn = nil
        state = .idle
        // The reply may have ended while the microphone died, and nothing else would start the next turn.
        if !speaking { resumeVoiceMode() }
        if let id { await send(.cancel(id: id)) }
    }

    /// A call or Siri took the microphone while recording. What was recorded before it is sent as usual, and the user sees that the
    /// message was cut short. With nothing recorded yet it is dropped like any other failure.
    private func micInterrupted(_ source: any MicSource, _ reason: String) async {
        guard mic === source, state == .recording else { return }
        guard !recordedPCM.isEmpty else { return await micDied(source, reason) }
        await endRecording()
        if errorMessage == nil { errorMessage = "Cut short: \(reason) What you said before is sent." }
    }

    private func endRecording() async {
        guard let id = streamID else { return }
        PhoneHopLog.mark("phone.voice.stop")
        turn = nil
        mic?.stop()
        mic = nil
        state = .transcribing
        if carry { carried.insert(id) }
        // The chat shows the message before the last frames go out, so Stop answers at once.
        if streamMode == .send { onSend(.started(id: id, carry: carry)) }
        var framer = await pump?.value ?? VoiceFramer()
        pump = nil
        guard streamID == id else { return }
        // The Mac was out of reach, or an earlier message still waits. The recording is saved and sent after it.
        if streamMode == .send, offline || hasEarlierMessages() {
            if !offline { await send(.cancel(id: id)) }
            saveOffline(id)
            return resumeVoiceMode()
        }
        guard let channel = channel ?? ensureChannel() else { return fail("The Mac is not reachable.") }
        PhoneHopLog.mark("phone.voice.upload.start")
        do {
            let last = framer.flush()
            if let last { recorded.append(last) }
            // Kept before the first send that can fail, so Retry has the audio after any upload error.
            if streamMode == .send { retained[id] = recorded }
            if let last { try await channel.send(binary: last) }
            try await channel.send(text: VoiceClientMessage.end(id: id).json)
        } catch {
            guard voiceModeOn, streamMode == .send else { return fail("The Mac is not reachable.") }
            // The connection dropped during the upload. Voice mode stays on and the message goes out again from the outbox.
            offline = true
            saveOffline(id)
            beginReconnect()
            return resumeVoiceMode()
        }
        PhoneHopLog.mark("phone.voice.upload.done")
        startKeepAlive()
        watchForText(id)
    }

    private func watchForText(_ id: String) {
        let timeout = Self.transcribeTimeout
        Task { [weak self] in
            // The phone loads its speech model when the first message needs it. That time is not the answer's time.
            await self?.waitForModels()
            try? await Task.sleep(for: timeout)
            guard let self, state == .transcribing, streamID == id else { return }
            finishSaved(.failed("The Mac did not send the text back. Try again."))
            // A slow Mac does not end voice mode. The message waits in the outbox and goes out again, and the phone listens on.
            if voiceModeOn, streamMode == .send, savedWaiter == nil {
                saveOffline(id)
                return resumeVoiceMode()
            }
            fail("The Mac did not send the text back. Try again.")
        }
    }

    /// Sends the audio of a failed voice message again, from the first frame. A second call while the first runs does nothing.
    func resend(_ id: String) async {
        guard state == .idle, let frames = retained[id] else {
            // The pending message is already in the sending state. Without this it would stay there.
            if state == .idle { onSend(.failed(id: id, reason: "The recording is gone. Record it again.")) }
            return
        }
        errorMessage = nil
        // The state changes before the first await, so a second tap finds the model busy.
        state = .transcribing
        streamID = id
        streamMode = .send
        carry = carried.contains(id)
        guard let channel = ensureChannel() else { return fail("The Mac is not reachable.") }
        PhoneHopLog.mark("phone.voice.upload.start")
        do {
            try await channel.send(text: VoiceClientMessage.ttsEnable(voiceModeOn).json)
            try await channel.send(text: VoiceClientMessage.start(id: id, mode: carry ? .draft : .send).json)
            for frame in frames { try await channel.send(binary: frame) }
            try await channel.send(text: VoiceClientMessage.end(id: id).json)
        } catch {
            return fail("The Mac is not reachable.")
        }
        PhoneHopLog.mark("phone.voice.upload.done")
        watchForText(id)
    }

    /// Asks the Mac for the text of a recording saved on the phone. Nothing goes in the chat: the app sends the text itself.
    /// Returns `.unreachable` when the Mac cannot be reached or the model is busy with another recording, so the message keeps waiting.
    func transcribeSaved(_ id: String, _ pcm: Data) async -> SavedTranscript {
        guard state == .idle, savedWaiter == nil, let channel = ensureChannel() else { return .unreachable }
        errorMessage = nil
        state = .transcribing
        streamID = id
        streamMode = .draft
        carry = false
        return await withCheckedContinuation { (continuation: CheckedContinuation<SavedTranscript, Never>) in
            savedWaiter = continuation
            Task { [weak self] in
                do {
                    try await channel.send(text: VoiceClientMessage.start(id: id, mode: .draft).json)
                    var framer = VoiceFramer()
                    for frame in framer.append(pcm) { try await channel.send(binary: frame) }
                    if let last = framer.flush() { try await channel.send(binary: last) }
                    try await channel.send(text: VoiceClientMessage.end(id: id).json)
                } catch {
                    self?.finishSaved(.unreachable)
                    self?.resetAfterSaved()
                    return
                }
                self?.watchForText(id)
            }
        }
    }

    private func finishSaved(_ result: SavedTranscript) {
        guard let waiter = savedWaiter else { return }
        savedWaiter = nil
        waiter.resume(returning: result)
    }

    private func resetAfterSaved() {
        streamID = nil
        state = .idle
    }

    /// Cuts the reply that plays or arrives. The player stops before `tts.stop` goes out.
    func stopSpeaking() async {
        guard player.isBusy else { return }
        cancelReplay()
        player.stop()
        await send(.ttsStop)
    }

    /// The speaker button of a reply: reads the message aloud, or stops it when it is the one being read. Works outside voice mode.
    func toggleReading(_ item: String) async {
        if readingItem == item {
            pendingRead = nil
            await stopSpeaking()
            return
        }
        errorMessage = nil
        // Whatever plays stops on the phone first, as when the mic is tapped.
        await stopSpeaking()
        guard let channel = ensureChannel() else { return }
        player.begin(reply: item)
        pendingRead = item
        readTimeout?.cancel()
        readTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.readTimeout)
            guard !Task.isCancelled, let self, pendingRead == item else { return }
            pendingRead = nil
            player.stop()
            errorMessage = "The Mac did not answer. Update ironpet on the Mac to read replies aloud."
        }
        do { try await channel.send(text: VoiceClientMessage.ttsSpeak(item: item).json) } catch {
            pendingRead = nil
            readTimeout?.cancel()
            player.stop()
            errorMessage = "The Mac is not reachable."
        }
    }

    /// The user typed in the composer. A reply that plays stops at once.
    func userTyped() {
        guard player.isBusy else { return }
        Task { await stopSpeaking() }
    }

    // MARK: Keeping the app running

    /// While the phone waits for the reply of a call, no audio runs and the system suspends the app, and the voice socket with it. A
    /// second microphone listens and drops everything until the next turn takes over. It never sends a frame.
    private func startKeepAlive() {
        guard callOn, voiceModeOn, keepAlive == nil else { return }
        let keep = KeepAliveMic(source: makeMic())
        keepAlive = keep
        let source = keep.source
        keep.starting = Task { [weak self, weak keep] in
            do {
                let audio = try await source.start()
                guard let self, let keep, keepAlive === keep else { return source.stop() }
                source.onFailure = { [weak self, weak keep] reason in
                    Task { @MainActor in
                        guard let self, let keep, self.keepAlive === keep else { return }
                        self.keepAlive = nil
                        self.connectionLog("the microphone that keeps the app running stopped: \(reason)")
                    }
                }
                for await _ in audio {}
            } catch {
                guard let self, let keep, keepAlive === keep else { return }
                keepAlive = nil
                connectionLog("the microphone that keeps the app running did not start: \(error.localizedDescription)")
            }
        }
    }

    /// Stops the microphone of `startKeepAlive`. The returned task ends when it has stopped, so the next microphone starts after it.
    private func releaseKeepAlive() -> Task<Void, Never>? {
        guard let keep = keepAlive else { return nil }
        keepAlive = nil
        let starting = keep.starting
        let source = keep.source
        return Task {
            // A microphone that is still starting stops once it has started.
            source.stop()
            starting?.cancel()
            _ = await starting?.value
            source.stop()
        }
    }

    // MARK: Ping

    private func startPinging() {
        guard pinger == nil else { return }
        pinger = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard !Task.isCancelled, let self else { return }
                await pingOnce()
            }
        }
    }

    /// One ping. A pong that does not come in time, or a ping that throws, drops the socket and starts the reconnect.
    private func pingOnce() async {
        guard voiceModeOn, reconnecting == nil, let pinged = channel else { return }
        let race = CallStartRace()
        let timeout = Self.pongTimeout
        let answered = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            race.done = done
            Task { @MainActor in
                do { try await pinged.ping(); race.finish(true) } catch {
                    race.note = Self.describe(error)
                    race.finish(false)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                race.finish(false)
            }
        }
        guard !answered, voiceModeOn, channel === pinged, reconnecting == nil else { return }
        connectionLog("ping failed: \(race.note ?? "no pong in time"), dropping the socket")
        dropChannel()
        connectionLost()
    }

    /// The error as one line for the log. It names the system error, never the content of a message.
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(error.localizedDescription)"
    }

    /// Logs a scene change while voice mode is on, so a drop in the background can be tied to the app going there.
    func sceneChanged(_ phase: String) {
        guard voiceModeOn else { return }
        connectionLog("app scene: \(phase)")
    }

    // MARK: Missed replies

    /// After a reconnect that followed a missed reply: waits for a running turn to end, then reads the replies of the chat after the
    /// user's last message, one after another.
    private func replayMissed() {
        guard missedPending, voiceModeOn else { return }
        missedPending = false
        replayTask?.cancel()
        replayPending = true
        replaying = nil
        replayTask = Task { [weak self] in
            guard let self else { return }
            var ids = replayRemaining
            replayRemaining = nil
            if ids == nil {
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: Self.replayTimeout)
                var chat = await missedReplies()
                while chat.running, clock.now < deadline, !Task.isCancelled, voiceModeOn {
                    try? await Task.sleep(for: Self.reconnectInterval)
                    chat = await missedReplies()
                }
                guard !Task.isCancelled, voiceModeOn else { return }
                if chat.running {
                    connectionLog("the replay gave up: the turn still runs")
                    return finishReplay()
                }
                ids = chat.ids
            }
            guard !Task.isCancelled, voiceModeOn else { return }
            connectionLog("replaying \(ids?.count ?? 0) missed replies")
            replayIDs = ids ?? []
            if replayIDs.isEmpty { waitingForReply = false }
            await speakNextReplay()
        }
    }

    /// Asks the Mac for the next missed reply. Its end brings the one after it.
    private func speakNextReplay() async {
        guard replayPending, voiceModeOn, replaying == nil else { return }
        guard !replayIDs.isEmpty else { return finishReplay() }
        let item = replayIDs.removeFirst()
        guard let channel = ensureChannel() else {
            replayIDs.insert(item, at: 0)
            return
        }
        replaying = item
        player.begin(reply: item)
        pendingRead = item
        readTimeout?.cancel()
        readTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.readTimeout)
            guard !Task.isCancelled, let self, pendingRead == item else { return }
            pendingRead = nil
            player.stop()
            cancelReplay()
        }
        do { try await channel.send(text: VoiceClientMessage.ttsSpeak(item: item).json) } catch {
            // A socket that fails here ends in `channelClosed`, which notes this reply and the rest as missed.
            pendingRead = nil
            readTimeout?.cancel()
            player.stop()
            replayRemaining = [item] + replayIDs
            missedPending = true
            replayIDs = []
            replaying = nil
            replayPending = false
        }
    }

    private func finishReplay() {
        replayPending = false
        replaying = nil
        replayIDs = []
        replayTask = nil
        waitingForReply = false
    }

    private func cancelReplay() {
        replayTask?.cancel()
        replayTask = nil
        replayPending = false
        replaying = nil
        replayIDs = []
    }

    // MARK: Socket

    /// Writes to the socket, opening it first when it is not open.
    private func send(_ message: VoiceClientMessage) async {
        try? await (channel ?? ensureChannel())?.send(text: message.json)
    }

    /// Closes the socket so the next `ensureChannel` opens a new one.
    private func dropChannel() {
        listener?.cancel()
        listener = nil
        channel?.close()
        channel = nil
    }

    private func ensureChannel() -> (any VoiceChannel)? {
        if let channel { return channel }
        let opened = openChannel()
        channel = opened
        connectionLog("socket opened")
        let incoming = opened.incoming()
        listener = Task { [weak self] in
            var failure: Error?
            do {
                for try await message in incoming { self?.handle(message) }
            } catch { failure = error }
            self?.channelClosed(opened, failure)
        }
        return opened
    }

    private func channelClosed(_ closed: any VoiceChannel, _ failure: Error? = nil) {
        guard channel === closed else { return }
        if voiceModeOn { connectionLog("socket dropped: \(failure.map { Self.describe($0) } ?? "closed by the Mac")") }
        channel = nil
        // A try that is running sees the closed socket itself. Voice mode never ends for a lost connection.
        if reconnecting != nil { return }
        if voiceModeOn { return connectionLost() }
        finishSaved(.unreachable)
        if state == .transcribing, streamMode == .send, let id = streamID {
            onSend(.failed(id: id, reason: "The connection to the Mac closed."))
        }
        for id in awaitingChat { onSend(.failed(id: id, reason: "The connection to the Mac closed.")) }
        awaitingChat = []
        // Voice mode waiting for a reply has state idle, so it ends here too and the Live Activity follows.
        if state != .idle || voiceModeOn {
            endVoiceMode(reason: "The connection to the Mac closed.")
            mic?.stop()
            mic = nil
            pump?.cancel()
            pump = nil
            streamID = nil
            state = .idle
            errorMessage = "The connection to the Mac closed."
        }
        if player.isBusy || pendingRead != nil {
            pendingRead = nil
            readTimeout?.cancel()
            if errorMessage == nil { errorMessage = "The connection to the Mac closed, so the reply stopped." }
        }
        player.stop()
    }

    /// Drops the message that runs and shows why. Voice mode stays on and listens again, and a lost connection starts the reconnect:
    /// only the user, or a microphone that cannot listen (`endsVoiceMode`), ends it.
    private func fail(_ message: String, endsVoiceMode: Bool = false) {
        if endsVoiceMode { endVoiceMode(reason: message) }
        if state == .transcribing, streamMode == .send, let id = streamID { onSend(.failed(id: id, reason: message)) }
        mic?.stop()
        mic = nil
        pump?.cancel()
        pump = nil
        streamID = nil
        state = .idle
        errorMessage = message
        waitingForReply = false
        guard voiceModeOn else { return }
        voiceNotice = message
        if message == Self.notReachableMessage { offline = true; beginReconnect() }
        resumeVoiceMode()
    }

    static let notReachableMessage = "The Mac is not reachable."

    func handle(_ message: VoiceInbound) {
        switch message {
        case .text(let text):
            guard let parsed = VoiceServerMessage.parse(text) else { return }
            switch parsed {
            case .transcript(let id, let text):
                guard id == streamID else { return }
                PhoneHopLog.mark("phone.voice.ack")
                voiceNotice = nil
                streamID = nil
                state = .idle
                if let waiter = savedWaiter {
                    // A saved recording: the app sends the text itself.
                    savedWaiter = nil
                    waiter.resume(returning: text.isEmpty ? .empty : .text(text))
                    return
                }
                if streamMode == .send, carry {
                    retained[id] = nil
                    carried.remove(id)
                    onSend(.text(id: id, text: text))
                } else if streamMode == .send {
                    retained[id] = nil
                    if text.isEmpty {
                        onSend(.discarded(id: id))
                    } else {
                        awaitingChat.insert(id)
                        onSend(.transcribed(id: id, text: text))
                    }
                }
                if !text.isEmpty { onTranscript(text, streamMode); waitingForReply = voiceModeOn && streamMode == .send }
                // A dictation that comes back empty must say so, or the composer just stays empty. Voice mode keeps listening instead.
                else if streamMode == .draft, !voiceModeOn { errorMessage = Self.nothingHeard }
                // An empty message has no reply to wait for, so the next turn starts.
                if text.isEmpty { resumeVoiceMode() }
            case .error(let id, let message):
                if let waiter = savedWaiter, id == streamID {
                    savedWaiter = nil
                    waiter.resume(returning: .failed(message))
                }
                errorMessage = message
                waitingForReply = false
                if let id, awaitingChat.remove(id) != nil {
                    onSend(.failed(id: id, reason: message))
                    // The Mac refused the message, not the connection. Voice mode stays on and listens again.
                    if voiceModeOn { voiceNotice = message; resumeVoiceMode() }
                }
                if let id, id == streamID {
                    if state == .transcribing, streamMode == .send { onSend(.failed(id: id, reason: message)) }
                    // The Mac refused or ended the stream. A mic that still runs would keep sending frames nobody reads.
                    // Voice mode stays on and listens for the next message, with the reason on screen.
                    if voiceModeOn { voiceNotice = message }
                    mic?.stop()
                    mic = nil
                    pump?.cancel()
                    pump = nil
                    streamID = nil
                    state = .idle
                    resumeVoiceMode()
                }
            case .ttsChunk(let reply, _, _):
                // The replay waits for its own replies. The reply of a turn the Mac sends meanwhile is read after it, from the chat.
                if replayPending, reply != replaying {
                    announcedReply = nil
                    return
                }
                if pendingRead == reply { pendingRead = nil }
                announcedReply = reply
                waitingForReply = false
                player.receive(reply: reply)
            case .ttsEnd(let reply):
                if replayPending, reply != replaying { return }
                if pendingRead == reply { pendingRead = nil }
                player.finish(reply: reply)
                waitingForReply = false
                if replayPending {
                    replaying = nil
                    readTimeout?.cancel()
                    Task { await speakNextReplay() }
                }
                // A reply with no audio, such as a failed turn, leaves nothing to wait for. A reply that plays resumes when it ends.
                resumeVoiceMode()
            }
        case .binary(let data):
            guard let clip = VoiceWire.parseTTSFrame(data), let reply = announcedReply else { return }
            player.add(reply: reply, wav: clip.wav)
        }
    }
}
