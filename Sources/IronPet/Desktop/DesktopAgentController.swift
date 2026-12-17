import AppKit
import Carbon
import Combine
import IronPetCore
import IronPetKit

/// The desktop agent's shortcut on the Mac. One press records a request, the transcript goes straight to `DesktopAgent` and the agent
/// carries it out on screen. It is separate from the chat: no chat turn, no agent process. While it works, the pill shows what it does
/// and asks before anything risky, the marker shows where it acts, the user's own keyboard or mouse pauses it, and Esc twice stops it.
@MainActor
final class DesktopAgentController {
    let recorder = SpokenMessageRecorder()
    let agent: DesktopAgent

    private let model = DesktopAgentPillModel()
    private lazy var pill = DesktopAgentPillPanel(model: model)
    private let marker = DesktopMarker()
    private lazy var lantern = DesktopLanternPanel(model: model)
    /// The frame of the element being acted on (Cocoa coordinates), so the capsule stays off it.
    private var targetFrame: CGRect?
    /// Records the spoken yes or no to a question.
    private let answer = SpokenMessageRecorder()
    private let transport = URLSessionDesktopTransport()
    private let keys: () -> BuiltinAgentKeys
    private let codex = DesktopCodexServer(launcher: ProcessDesktopCodexLauncher())
    private let config: () -> Config
    /// Builds the model for the provider chosen in Settings. Reads the keys when it is used, so a key saved later works.
    private var providers: DesktopProviders { DesktopProviders(keys: keys(), transport: transport, codex: codex) }

    /// The pet's frame, to place the pill next to it.
    var petFrame: () -> CGRect = { .zero }
    /// Opens Settings on the page with the model key.
    var openSettings: () -> Void = {}
    /// Why the pet must not listen right now ("a call", "a meeting recording"), or nil.
    var quietReason: () -> String? = { nil } {
        didSet {
            recorder.quietReason = quietReason
            answer.quietReason = quietReason
        }
    }
    var voiceKey = VoiceKey.unsupported {
        didSet {
            recorder.voiceKey = voiceKey
            answer.voiceKey = voiceKey
            voice.voiceKey = voiceKey
        }
    }
    var onStateChange: () -> Void = {}
    /// Gives the desktop agent a way to ask the main chat agent (`ask_main_agent`).
    func connectMainAgent(_ asker: DesktopMainAsker, name: @escaping () -> String) {
        agent.mainAsker = asker
        agent.mainAgentName = name
    }
    /// The name "Passed to <name>" shows: the agent whose chat takes the request.
    func connectHandoverName(_ name: @escaping () -> String) { agent.handoverAgentName = name }

    /// Gives the desktop agent a way to pass a request to the main chat agent (`hand_over`).
    func connectHandover(_ send: @escaping (DesktopHandoverRequest) async -> DesktopHandoverResult) {
        agent.handOver = send
    }

    /// Lets a spoken answer reach the main agent: what its chat waits for, and how an answer is sent (words, a choice, or a notice).
    func connectFollowUps(waiting: @escaping () -> DesktopMainWaiting, send: @escaping (DesktopMainAnswer) -> Void) {
        agent.mainWaiting = waiting
        sendToMain = send
    }
    private var sendToMain: (DesktopMainAnswer) -> Void = { _ in }

    /// A reply of the main agent was read aloud. When it ends with a question, a short answer goes to it.
    func mainReplyRead(_ text: String) {
        agent.mainQuestion = DesktopMainQuestion.ending(text, at: Date())
    }

    /// Something was sent to the main agent's chat, so its last question is no longer the one the user means.
    func mainChatMoved() { agent.mainQuestion = nil }

    /// Shares the room with the chat's voice, which reads the answer of a handed-over request.
    lazy var sharing: ChatVoiceSharing = {
        let sharing = ChatVoiceSharing()
        sharing.userSpeaking = { [weak self] in
            guard let self else { return false }
            return self.agent.speechInProgress || self.followUp?.speaking == true
        }
        sharing.liveTranscript = { [weak self] in
            guard let live = self?.live, live.isListening else { return "" }
            return live.transcript
        }
        sharing.ownVoiceSpeaking = { [weak self] in self?.voice.isSpeaking == true }
        sharing.questionWaiting = { [weak self] in self?.pending != nil }
        return sharing
    }()
    var chatVoice: ChatVoiceLink {
        get { sharing.link }
        set { sharing.link = newValue }
    }
    var holdsChatVoice: Bool { sharing.holds }

    var isAskingMain: Bool { agent.askingMain }
    /// The pet follows this: its animation changes, it never moves.
    var onPresence: (DesktopPresence) -> Void = { _ in }

    private var timing = DesktopTiming()
    private var started = Date()
    private var transcribingSince: Date?
    private var escape: HotKey?
    private var monitor: Any?
    private var pending: CheckedContinuation<Bool, Never>?
    private var pendingTimeout: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastMouse: CGPoint?
    /// The live request in progress, and its microphone. Nil when the recorder path runs.
    private var live: DesktopLiveSession?
    private var liveMic: LiveDesktopMic?
    private var micStart = DesktopMicStart()
    /// The open microphone while a request runs and a few seconds after: it cuts the speech into sentences for `agent.hear`.
    private var followUp: DesktopFollowUpListener?
    private var micWindow = DesktopMicWindow()
    private var stepPresence: DesktopPresence?
    /// Desktop mode: on after the shortcut, it listens across requests until the shortcut, Esc twice or the Off control turns it off.
    private var mode = DesktopMode()
    var isModeOn: Bool { mode.isOn }
    private var modeWatch: Task<Void, Never>?
    private var escRelease: Task<Void, Never>?
    /// Reads replies aloud with the voice mode's voice, speed and output device.
    private let voice = SpeechPlayer()
    /// Goes quiet at the first sound of the user's voice, resumes when no words follow.
    private var voiceCut = DesktopVoiceCut()
    /// The mode turned on or off. The app uses it so that voice mode and desktop mode never both hold the microphone.
    var onModeChange: (Bool) -> Void = { _ in }
    /// Voice mode holds the microphone, so desktop mode turns off.
    var voiceModeActive: () -> Bool = { false }
    /// Ends voice mode, so desktop mode can take the microphone.
    /// The request as said, for recognising a spoken correction.
    private var requestText = ""
    private var heardGeneration = 0
    private var idleTask: Task<Void, Never>?
    private var smoother = DesktopLevelSmoother()
    private var lastLevelAt = Date.distantPast
    private var micWatch: Task<Void, Never>?
    /// Counts the stops (Esc, the shortcut, the x). A follow-up request that waited for the old run to end checks it before it starts.
    private var stopEpoch = 0
    /// Parakeet is loaded, so a press can listen live. False until the first warm-up ends, since the first load compiles the model.
    private var liveReady = false
    private var liveWarming = false
    private static let log = Log(subsystem: "com.ironpet", category: "desktop-agent")

    static let escapeHotKeyID: UInt32 = 16
    static let hotKeyID: UInt32 = 15
    /// A yes or no that nobody answers is a no.
    static let answerTimeout: TimeInterval = 30

    /// The desktop agent's shortcut to register: nil unless desktop control and voice notes are on and the shortcut is set. The agent
    /// operates other apps and transcribes with the voice server, so a feature that is off owns no key.
    nonisolated static func hotkey(in config: Config) -> String? {
        guard config.desktopControl.enabled, config.voice.enabled, !config.hotkeys.desktopAgent.isEmpty else { return nil }
        return config.hotkeys.desktopAgent
    }

    init(screen: DesktopScreen, keys: @escaping () -> BuiltinAgentKeys, config: @escaping () -> Config) {
        self.keys = keys
        self.config = config
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [weak screen] in screen?.appExists($0) ?? false }))
        agent.fastPath.appNameContinues = { [weak screen] in screen?.appNameContinues($0) ?? false }
        wire()
    }

    private func wire() {
        for recorder in [recorder, answer] {
            recorder.microphoneAllowed = { await VoiceController.microphoneAllowed() }
            recorder.makeMic = { ConversationMic() }
            recorder.endsAfterMessage = true
            recorder.endPauseSeconds = { [weak self] in self?.config().desktopControl.agentEndPauseSeconds ?? Config.DesktopControl.defaultAgentEndPauseSeconds }
        }
        recorder.onStarted = { [weak self] in self?.listening() }
        recorder.onEnded = { [weak self] in self?.recordingEnded() }
        recorder.onStartFailed = { [weak self] in
            // A recorder that cannot start would be tried again and again by the mode, so the mode ends.
            self?.modeFailed()
            self?.dismissPill()
        }
        recorder.onMessage = { [weak self] text in self?.heard(text) }
        recorder.onFailure = { [weak self] message in
            self?.modeFailed()
            self?.fail(message)
        }
        recorder.$state.removeDuplicates().sink { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.recorderState(state) } } // the handler runs on the main thread
        }.store(in: &cancellables)
        answer.onMessage = { [weak self] text in
            guard let self else { return }
            // The question is spoken while the microphone listens, so a yes that is part of its own voice is not an answer.
            if DesktopAnswer.isYes(text), self.agent.echo.isEcho(text, from: self.askedAt, to: Date(), path: "answer") { return self.resolve(false) }
            self.resolve(DesktopAnswer.isYes(text))
        }
        answer.onEnded = { [weak self] in self?.resolve(false) }
        answer.onFailure = { _ in }

        agent.makeProvider = { [weak self] in self?.makeProvider() }
        agent.confirm = { [weak self] question in await self?.ask(question) ?? false }
        agent.dismissConfirmation = { [weak self] in self?.resolve(false) }
        agent.showMarker = { [weak self] point in self?.marker.move(to: point) }
        agent.showTarget = { [weak self] highlight in
            self?.marker.show(highlight)
            self?.noteTarget(highlight)
        }
        agent.writeLog = { Self.log.notice($0) }
        if let service = agent.screen as? ServiceDesktopScreen {
            service.drawSink = { [weak self] shapes, window, app in
                MainActor.assumeIsolated { self?.drawing(shapes, window: window, app: app) } // ServiceDesktopScreen is main-actor, so this runs on the main thread
            }
            service.drawAvoid = { [weak self] in MainActor.assumeIsolated { self?.pillArea() ?? [] } } // called from the main-actor screen
        }
        agent.onStatus = { [weak self] status in self?.working(status) }
        agent.onCapture = { [weak self] preview in
            guard let self, self.model.captured != preview else { return }
            self.model.captured = preview
            if self.model.mode == .working { self.refresh() }
        }
        agent.onSteps = { [weak self] line in
            guard let self, self.model.step != line else { return }
            self.model.step = line
            if self.model.mode == .working { self.refresh() }
        }
        agent.onPresence = { [weak self] presence in
            self?.stepPresence = presence
            self?.refresh()
        }
        agent.onState = { [weak self] state in self?.agentState(state) }
        model.onYes = { [weak self] in self?.resolve(true) }
        model.onNo = { [weak self] in self?.resolve(false) }
        model.onStop = { [weak self] in self?.stop("pill") }
        model.onSettings = { [weak self] in self?.openSettings() }
        model.onResume = { [weak self] in self?.agent.resume() }
        model.onOff = { [weak self] in self?.turnModeOff("the Off control") }
        agent.onBargeIn = { [weak self] in
            self?.voiceCut.confirmed()
            self?.voice.stop()
            // The user talks over the chat's answer: that message stops. Never when the chat is not speaking, since any stop of the shared
            // speaker silences the rest of a running turn.
            if self?.chatVoice.isSpeaking() == true { self?.chatVoice.cutMessage() }
        }
        agent.locked = { WakeWordController.screenLocked() }
        agent.route = { [weak self] in self?.currentRoute() ?? .desktopAgent }
        agent.modeOn = { [weak self] in self?.mode.isOn == true }
        agent.onCountdown = { [weak self] value in
            guard let self, self.model.countdown != value else { return }
            self.model.countdown = value
            if self.model.mode == .working { self.refresh() }
        }
        // Every voice player writes what it says into the shared guard, so the chat's read-aloud and spoken updates are covered too.
        agent.echo = .shared
        agent.echo.log = { Self.log.notice($0) }
        model.onRetry = { [weak self] in
            guard let self, !self.requestText.isEmpty else { return }
            // A request that stopped part way goes on from there. Running it again would repeat the steps that are done.
            self.startFollowUpRequest(self.model.canResume && self.agent.canContinue ? "continue" : self.requestText)
        }
    }

    /// Which way the next request goes. Asked for each request, so a change of setting or a lock takes effect without restarting the mode.
    private func currentRoute() -> DesktopRoute {
        let control = config().desktopControl
        var modelReady = false
        if control.enabled, case .ready = providers.resolve(control) { modelReady = true }
        return DesktopRoute.choose(desktopControl: control.enabled, accessibility: agent.screen.unavailable == nil,
                                   modelReady: modelReady, locked: agent.locked())
    }

    /// The model the Settings choice names, or nil with the reason in `agent.missingKey`, so no request is sent.
    private func makeProvider() -> DesktopModelProvider? {
        switch providers.resolve(config().desktopControl) {
        case .ready(let provider):
            return provider
        case .missing(let problem):
            agent.missingKey = problem
            return nil
        }
    }

    /// Earlier requests the next one would carry along, for the "New conversation" menu item.
    var earlierRequests: Int { agent.earlierRequests }

    /// "New conversation": the next request carries no history.
    func newConversation() { agent.newConversation() }

    /// Quits the Codex app-server, so no child process outlives the app.
    func shutdown() {
        stop("quit")
        agent.clearCaptures()
        let codex = codex
        Task { await codex.shutdown() }
    }

    var isActive: Bool { recorder.isActive || agent.isRunning || live != nil }

    // MARK: Shortcut

    /// The shortcut: starts recording a request, ends the recording, resumes a paused request, or stops a running one.
    func press() {
        if agent.state == .paused { return agent.resume() }
        // Desktop mode is on: the shortcut turns it off.
        if mode.isOn { return turnModeOff("the shortcut") }
        // The microphone is open for a follow-up and nothing runs: the shortcut closes it.
        if followUp != nil, !agent.isRunning { return closeFollowUp() }
        // A second press while listening live takes what was said as final, and the request starts at once.
        if let live, live.isListening { return live.endNow() }
        if agent.isRunning { return stop("shortcut") }
        if recorder.isActive { return recorder.press() }
        turnModeOn()
    }

    /// The shortcut turns desktop mode on when the microphone can listen live. Without live transcription it is one request per press, as before.
    private func turnModeOn() {
        guard DesktopModeRule.canStart(voiceEnabled: config().voice.enabled) else {
            return startListening()
        }
        // Voice mode holds the microphone: starting desktop mode ends it.
        mode.turnOn()
        micWindow.persistent = true
        model.modeOn = true
        onModeChange(true)
        startModeWatch()
        warmLive()
        startListening()
    }

    /// Turns the mode on without the shortcut, which stays unregistered while desktop control is off. Tests use it, and so will the wake
    /// word and the chat button. Does nothing while voice notes are off or the mode is on.
    func startMode() {
        guard !mode.isOn, DesktopModeRule.canStart(voiceEnabled: config().voice.enabled) else { return }
        turnModeOn()
    }

    /// Desktop control went off. The mode stays on and its requests go to the main agent. A request the desktop agent runs stops.
    func desktopControlTurnedOff() {
        guard mode.isOn else { return stop("settings") }
        agent.stop(reason: "settings")
        resolve(false)
        clearDrawing("settings")
        marker.hide()
    }

    /// Only the shortcut, Esc twice or the Off control (or voice mode) turns it off. It closes the microphone and stops what runs.
    func turnModeOff(_ reason: String, alreadyOff: Bool = false) {
        // `DesktopMode.esc` ends the mode itself on the second Esc, and the controller still has to close what it holds.
        guard mode.isOn || alreadyOff else { return }
        mode.turnOff()
        agent.triggers?.clearSession()
        micWindow.persistent = false
        model.modeOn = false
        modeWatch?.cancel()
        modeWatch = nil
        escRelease?.cancel()
        escRelease = nil
        voice.stop()
        stop(reason)
        closeFollowUp(force: true)
        if live != nil { endLive() }
        // Esc goes back to the other apps, also when no microphone was open to release it.
        escape = nil
        onModeChange(false)
        dismissPill()
        agent.clearCaptures()
    }

    /// While the mode is on: voice mode taking the microphone turns it off, and a call, a meeting recording or a locked screen close the
    /// microphone until they end. Half a second is fast enough for either and runs only while the mode is on.
    private func startModeWatch() {
        modeWatch?.cancel()
        modeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.mode.isOn else { return }
                if self.voiceModeActive() { return self.turnModeOff("voice mode took the microphone") }
                switch self.mode.quiet(self.quietReason()) {
                case .suspended(let reason): self.suspendMode(reason)
                case .resumed: self.resumeMode()
                case .none: break
                }
            }
        }
    }

    /// The microphone cannot be used, so the mode does not keep trying: it turns off and the pill says why.
    private func modeFailed() {
        guard mode.isOn else { return }
        mode.turnOff()
        agent.triggers?.clearSession()
        micWindow.persistent = false
        model.modeOn = false
        model.compact = false
        modeWatch?.cancel()
        modeWatch = nil
        escRelease?.cancel()
        escRelease = nil
        voice.stop()
        onModeChange(false)
    }

    private func suspendMode(_ reason: String) {
        if recorder.isActive { recorder.cancel() }
        closeFollowUp(force: true)
        if live != nil { endLive() }
        voice.stop()
        showIdleListening()
    }

    private func resumeMode() {
        guard mode.listens, live == nil, followUp == nil, !agent.isRunning, !recorder.isActive else { return }
        startListening()
    }

    /// Desktop mode waits for the next request: a small capsule with the mic row and the Off control.
    private func showIdleListening() {
        // A request that still runs keeps its capsule; the small one comes when it ends.
        guard mode.isOn, !agent.isRunning else { return }
        model.mode = .listening
        model.title = mode.suspendedFor.map { "Paused during \($0)" } ?? "Listening"
        model.detail = ""
        model.offersSettings = false
        model.compact = true
        refresh()
    }

    private func armEscape() {
        guard escape == nil else { return }
        escape = HotKey(keyCode: kVK_Escape, modifiers: 0, id: Self.escapeHotKeyID) { [weak self] in
            MainActor.assumeIsolated { self?.escapePressed() } // the handler runs on the main thread
        }
    }

    /// With desktop mode on, one Esc stops the task and a second within a moment turns the mode off. Esc is held only while there is a
    /// task to stop (and for that moment), so it is not taken from other apps while the mode only listens.
    private func escapePressed() {
        guard mode.isOn else { return stop("Esc") }
        switch mode.esc(at: Date()) {
        case .off: turnModeOff("Esc twice", alreadyOff: true)
        case .stopTask:
            stop("Esc")
            escRelease?.cancel()
            escRelease = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((DesktopMode.escWindow + 0.1) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.escRelease = nil
                // A task that still runs releases Esc when it ends (`finished`).
                guard !self.agent.isRunning, self.pending == nil else { return }
                self.escape = nil
            }
        }
    }

    private var engine: DesktopSTT.Engine {
        let local = parakeetState == .ready || parakeetState == .preparing
        return DesktopSTT.engine(for: config().desktopControl, voice: config().voice, localModelReady: local)
    }
    /// What is wrong with the chosen speech engine, said when the shortcut is pressed so it never fails silently.
    private var pendingNotice: String?

    private var parakeetState: DesktopSTT.ParakeetState {
        if liveWarming || OnDeviceVoiceModels.shared.desktopPreparing { return .preparing }
        switch OnDeviceVoiceModels.shared.state(.transcription) {
        case .ready: return .ready
        case .downloading: return .downloading
        case .failed(let message): return .failed(message)
        case .notDownloaded: return .missing
        }
    }

    /// With a speech server the mic still stays open and listens live: speech detection runs here and each finished sentence is sent once.
    private func listenMode() -> DesktopListenMode {
        if case .server = engine { return .live }
        // With desktop control off nothing acts while the user talks, so live transcription alone decides.
        let control = config().desktopControl
        return DesktopListenMode.choose(actWhileTalking: control.actWhileTalking || !control.enabled, parakeetLoaded: liveReady)
    }

    /// The transcriber for live listening: Parakeet on this Mac, or the speech server with no other engine behind it.
    private func makeTranscriber() -> DesktopLiveTranscribing {
        guard case .server(let baseURL, let modelName) = engine else { return LiveParakeet() }
        let key = DesktopSpeechKey.load(picked: APIKeys.live.selectedValue(for: .desktopSpeech), voiceKey: voiceKey)
        return DesktopServerTranscriber(send: { samples in
            let pcm = samples.map { Int16(max(-1, min(1, $0)) * 32_767) }
            return try await Transcriber(baseURL: baseURL, model: modelName, apiKey: key, timeout: 30, usageFeature: .desktopTranscription).transcribe(wav: WAV.encode(pcm))
        }, onError: { [weak self] message in
            Task { @MainActor in self?.fail(message) }
        })
    }

    /// An engine chosen in the Desktop agent section also decides the recorder path and the spoken yes or no. Not chosen: as before.
    private func applyTranscriptionChoice() {
        guard config().desktopControl.speech != nil else { return }
        let engine = engine
        let key = DesktopSpeechKey.load(picked: APIKeys.live.selectedValue(for: .desktopSpeech), voiceKey: voiceKey)
        let transcribe: (Data) async throws -> String = { wav in
            switch engine {
            case .device:
                return try await Transcriber(baseURL: "", model: "", apiKey: nil, timeout: 30, onDevice: OnDeviceSpeech.shared, onDeviceModel: .parakeetUltra).transcribe(wav: wav)
            case .server(let baseURL, let modelName):
                return try await Transcriber(baseURL: baseURL, model: modelName, apiKey: key, timeout: 30, usageFeature: .desktopTranscription).transcribe(wav: wav)
            }
        }
        recorder.transcribe = transcribe
        answer.transcribe = transcribe
    }

    private func startListening() {
        started = Date()
        timing = DesktopTiming(started: started)
        transcribingSince = nil
        applyTranscriptionChoice()
        let hasKey = DesktopSpeechKey.load(picked: APIKeys.live.selectedValue(for: .desktopSpeech), voiceKey: voiceKey) != nil
        if let problem = DesktopSTT.problem(engine, parakeet: parakeetState, hasKeyIfRequired: hasKey), case .server = engine {
            modeFailed()
            return fail(problem)
        }
        switch listenMode() {
        case .live: startLive()
        case .recorder:
            pendingNotice = DesktopSTT.pillNotice(engine, parakeet: parakeetState)
            // A Mac without Parakeet records one request at a time. While the mode is on it records again after each one.
            warmLive()
            recorder.start()
        }
        if let provider = makeProvider() { Task { await provider.warm() } }
    }

    // MARK: Live listening

    /// Loads Parakeet in the background so the next press can listen live. A press before it is loaded uses the recorder.
    func warmLive() {
        warmMic()
        // With Desktop control on, the speech model loads in the background at launch, for the recorder path too. This never opens the mic.
        guard !liveReady, !liveWarming, config().desktopControl.enabled || mode.isOn,
              let engine = OnDeviceSpeech.shared.engine as? FluidSpeechEngine else { return }
        liveWarming = true
        OnDeviceVoiceModels.shared.desktopPreparing = true
        Task { [weak self] in
            let started = Date()
            let loaded = (try? await engine.warmUpLive()) != nil
            self?.liveWarming = false
            OnDeviceVoiceModels.shared.desktopPreparing = false
            self?.liveReady = loaded
            if let self, self.model.title == Self.loadingSpeech {
                self.model.title = loaded ? "Listening…" : self.model.title
                if loaded { self.model.detail = ""; self.refresh() }
            }
            Self.log.notice("Live transcription \(loaded ? "ready" : "did not load") after \(Int(Date().timeIntervalSince(started))) s.")
        }
    }

    private var micWarmed = false

    /// The first microphone start after a launch took about 5.5 s, so it is prepared early. This reads the input device and prepares an
    /// engine on a background queue. It never starts the engine and never installs a tap, so the microphone indicator stays off.
    private func warmMic() {
        guard !micWarmed, config().desktopControl.enabled || mode.isOn, config().desktopControl.actWhileTalking || !config().desktopControl.enabled else { return }
        micWarmed = true
        Task {
            if let seconds = await LiveDesktopMic.warmUp() {
                Self.log.notice("Microphone prepared in \(String(format: "%.1f", seconds)) s, not started.")
            } else {
                // No permission yet: nothing is touched before the user has allowed the microphone.
                micWarmed = false
            }
        }
    }

    private func startLive() {
        if let reason = quietReason() {
            fail("Voice doesn't listen during \(reason).")
            return
        }
        let session = makeLiveSession()
        micStart = DesktopMicStart()
        startingMic()
        let permissionAsked = Date()
        Task { [weak self] in
            let allowed = await VoiceController.microphoneAllowed()
            if allowed, let self { self.micStart.permissionChecked(timing: self.timing, since: permissionAsked) }
            guard allowed else {
                self?.modeFailed()
                self?.endLive()
                self?.fail("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.")
                return
            }
            guard let self, self.live === session else { return }
            let mic = LiveDesktopMic(voiceProcessing: config().desktopControl.speakReplies || chatVoice.canSpeak())
            mic.onSamples = { [weak self, weak session] samples in
                self?.firstAudio()
                self?.micLevel(samples)
                if let followUp = self?.followUp { followUp.feed(samples) } else { session?.feed(samples) }
            }
            mic.onFailure = { [weak self] message in
                self?.modeFailed()
                self?.endLive()
                self?.fail(message)
            }
            let micBegan = Date()
            do { try mic.start() } catch {
                modeFailed()
                endLive()
                fail("The microphone would not start. Check the input device and try again.")
                return
            }
            liveMic = mic
            micStart.micStarted(timing: timing, began: micBegan)
            session.start()
        }
    }

    /// The shortcut was pressed and the microphone is starting. Esc works, and the pill says so until sound arrives.
    private func startingMic() {
        if !mode.isOn || agent.isRunning { armEscape() }
        model.mode = .working
        model.title = micStart.title
        model.detail = ""
        model.offersSettings = false
        refresh()
    }

    /// Called for every buffer of the open microphone. The first one is the moment the pill may say "Listening…".
    private func firstAudio() {
        guard live != nil, micStart.audio(timing: timing, since: started) else { return }
        listening()
    }

    private func makeLiveSession() -> DesktopLiveSession {
        // With a speech server there is no text while the user talks, so nothing runs early: actions start once the sentence is sent.
        var serverEngine = false
        if case .server = engine { serverEngine = true }
        let session = DesktopLiveSession(transcriber: makeTranscriber(), timing: timing,
                                         parseFast: serverEngine ? { _ in nil } : { [weak self] in self?.agent.parseFast($0) })
        session.echo = agent.echo
        session.keepsListening = mode.isOn
        live = session
        session.canRunEarly = { [weak self] in self?.agent.canRunEarly($0) ?? true }
        agent.beginLive(timing: timing)
        session.runEarly = { [weak self] calls in await self?.agent.runEarly(calls) }
        session.startRequest = { [weak self] text, gate in await self?.startHeldRequest(text, gate: gate) ?? DesktopAgentResult(kind: .stopped, path: "stopped", summary: "Stopped.") }
        session.cancelRequest = { [weak self] in
            self?.agent.stop(reason: "you kept talking")
            // The user talks on, so the pill goes back to listening.
            self?.model.mode = .listening
            self?.model.title = "Listening…"
            self?.refresh()
        }
        session.isAnswer = { [weak self] words in self?.agent.mainAnswer(for: words) != nil }
        session.onAnswer = { [weak self] words in self?.sentence(words, heardAt: Date()) }
        session.onCaption = { [weak self] words in self?.model.detail = words }
        session.onSpeechEnd = { [weak self] in self?.speechEnded() }
        session.onFinish = { [weak self] result in self?.liveFinished(result) }
        return session
    }

    /// Starts the model request of a live session. A request the user cut short can still be winding down, so this waits for it.
    private func startHeldRequest(_ text: String, gate: DesktopActionGate) async -> DesktopAgentResult {
        for _ in 0..<100 where agent.isRunning && !gate.dropped { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard !gate.dropped else { return DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.") }
        guard let task = begin(text, timing: timing, gate: gate) else { return DesktopAgentResult(kind: .failed, path: "error", summary: "The desktop agent is busy.") }
        return await task.value
    }

    private func stopLiveMic() {
        liveMic?.stop()
        liveMic = nil
        if !mode.isOn { escape = nil }
        guard model.mode == .listening || !agent.isRunning else { return }
        model.mode = .working
        model.title = Self.gotIt
        refresh()
    }

    /// The first request is fully said. The microphone stays open so the user can talk to the agent while it works.
    private func speechEnded() {
        guard liveMic != nil, quietReason() == nil else { return stopLiveMic() }
        let listener = DesktopFollowUpListener(transcriber: makeTranscriber())
        listener.echo = agent.echo
        listener.onSentence = { [weak self] text, arrived in self?.sentence(text, heardAt: arrived) }
        listener.onEarly = { [weak self] kind in self?.early(kind) }
        listener.onSpeaking = { [weak self] speaking in self?.agent.speechInProgress = speaking }
        followUp = listener
        micWindow.runStarted()
        listener.start()
        model.micOpen = true
        if model.mode == .listening, !agent.isRunning {
            model.mode = .working
            model.title = Self.gotIt
        }
        refresh()
        watchMic()
    }

    /// Closes the microphone when the grace after the last request is over, or a call or meeting starts. Never in the middle of a sentence.
    private func watchMic() {
        micWatch?.cancel()
        micWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, let listener = self.followUp else { return }
                if self.quietReason() != nil || !self.micWindow.isOpen(at: Date(), speaking: listener.speaking) {
                    self.closeFollowUp()
                    return
                }
            }
        }
    }

    /// Closes the follow-up microphone: Esc, the shortcut, the x, the end of the grace, or a meeting.
    private func closeFollowUp(force: Bool = false) {
        // Desktop mode keeps the microphone open between requests. Only turning the mode off or a quiet time closes it.
        if mode.listens, !force { return }
        micWatch?.cancel()
        micWatch = nil
        micWindow.close()
        guard followUp != nil else { return }
        followUp?.cancel()
        followUp = nil
        agent.speechInProgress = false
        model.micOpen = false
        stopLiveMic()
        if !agent.isRunning, model.mode == .finished || model.mode == .failed || model.title == Self.gotIt { dismissPill() } else { refresh() }
        onStateChange()
    }

    /// "stop" or "wait" at the start of a sentence still being said.
    private func early(_ kind: DesktopInterrupt.Kind) {
        // Words that are the agent's own voice, or its tail, never stop it.
        guard !agent.echo.isActive(at: Date()) else { return }
        switch kind {
        case .stop: agent.stop(reason: "you said stop")
        case .wait: agent.pause()
        case .none, .retry: break
        }
    }

    /// The first sound of his voice pauses the reply within one mic chunk. Words that follow stop it for good (`onBargeIn`). No words
    /// resume it after 0.6 s. If the speakers keep pausing it, the cut gives up for this reply and says so in the log.
    private func cutVoice(rms: Float, seconds: Double) {
        let wasDisabled = voiceCut.disabled
        switch voiceCut.feed(rms: rms, seconds: seconds, voicePlaying: voice.isPlayingAudio || chatVoice.isPlaying()) {
        case .pause: voice.pause(); sharing.voiceCutPaused()
        case .resume: voice.resume(); sharing.voiceCutResumed()
        case .none: break
        }
        if voiceCut.disabled, !wasDisabled {
            Self.log.notice("Voice cut gave up for this reply: the reply paused itself \(DesktopVoiceCut.selfPauseLimit) times with no words after it, so its own sound reaches the microphone (level \(String(format: "%.3f", rms)))")
            voice.resume()
            chatVoice.resume()
        }
    }

    /// The loudness of a chunk, for the lantern's flame and the capsule's mic row. At most about 30 times a second, and only while the
    /// microphone is open.
    private func micLevel(_ samples: [Float]) {
        var sum: Float = 0
        for value in samples { sum += value * value }
        let rms = samples.isEmpty ? 0 : (sum / Float(samples.count)).squareRoot()
        smoother.add(DesktopLantern.level(rms: rms), seconds: Double(samples.count) / 16_000)
        cutVoice(rms: rms, seconds: Double(samples.count) / 16_000)
        let now = Date()
        guard now.timeIntervalSince(lastLevelAt) >= 0.033 else { return }
        lastLevelAt = now
        model.level = smoother.value
    }

    /// A finished sentence from the open microphone.
    private func sentence(_ text: String, heardAt: Date) {
        let heard = agent.hear(text, heardAt: heardAt, path: "sentence")
        if heard != .ignored {
            model.heard = text
            heardGeneration += 1
            let generation = heardGeneration
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self, generation == self.heardGeneration else { return }
                self.model.heard = ""
                self.model.correction = nil
                self.refresh()
            }
        }
        if heard == .queued {
            model.correction = DesktopCorrection.make(request: requestText, correction: text)
            stepPresence = model.correction == nil ? .changingCourse : .correction
            refresh()
        }
        switch heard {
        case .retry: model.onRetry()
        case .answered(let yes): resolve(yes)
        case .toMain(let answer): answerMain(answer)
        case .stopped(let rest): if !rest.isEmpty { startFollowUpRequest(rest) }
        case .request(let request): startFollowUpRequest(request)
        case .paused, .queued, .ignored: break
        }
    }

    /// A spoken answer for the main agent: its words, a choice in its form, or a notice that says what to click. The log holds no words.
    private func answerMain(_ answer: DesktopMainAnswer) {
        switch answer {
        case .words: Self.log.notice("A spoken answer went to the main agent")
        case .choice: Self.log.notice("A spoken choice answered the main agent's form")
        case .tell: Self.log.notice("A spoken answer was not sent: the main agent waits for a click")
        }
        if case .tell(let notice) = answer {
            model.detail = notice
            speak(notice)
            refresh()
            return
        }
        sendToMain(answer)
    }

    /// A request from the open microphone, after the one that is winding down has ended. Esc, the shortcut and the x end it before it
    /// starts: `stop` moves `stopEpoch`, and a request that waited through a stop is dropped.
    private func startFollowUpRequest(_ text: String) {
        let epoch = stopEpoch
        // The microphone stays open for the request that is about to start, so the watch cannot close it in the gap.
        if followUp != nil { micWindow.runStarted() }
        Task { [weak self] in
            for _ in 0..<150 where self?.agent.isRunning == true && self?.stopEpoch == epoch { try? await Task.sleep(nanoseconds: 20_000_000) }
            guard let self, self.stopEpoch == epoch else { return }
            self.started = Date()
            self.timing = DesktopTiming(started: self.started)
            self.run(text, timing: self.timing)
            // The agent was busy and the request never started, so the grace for the microphone starts now.
            if self.followUp != nil, !self.agent.isRunning { self.micWindow.runEnded(at: Date()) }
        }
    }

    private func endLive() {
        closeFollowUp()
        live?.cancel()
        live = nil
        stopLiveMic()
        agent.discardUnrecordedActions()
    }

    /// Desktop mode listens again after a request that left no open microphone (nothing was heard, an early command ran).
    private func rearm() {
        guard mode.listens else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, !self.recorder.isActive,
                  DesktopChatTurn.listensAgain(modeListens: self.mode.listens, sessionOpen: self.live != nil, followUpOpen: self.followUp != nil, running: self.agent.isRunning) else { return }
            self.startListening()
        }
    }

    /// The live request ended: with early actions only, with the model's result, or with nothing heard.
    private func liveFinished(_ result: DesktopAgentResult) {
        let session = live
        live = nil
        if followUp == nil { stopLiveMic() }
        if session != nil, !agent.isRunning, result.path.hasPrefix("live") { agent.logLive(timing, request: session?.transcript ?? "", result: result) }
        finished(result)
        onStateChange()
    }

    /// Drops a recording that has not become a request yet. A request that is running goes on.
    func cancelRecording() {
        // Desktop mode holds the microphone through a live session: dropping the session alone would leave the mode deaf.
        if mode.isOn { return turnModeOff("the recording was cancelled") }
        guard recorder.isActive || live != nil else { return }
        if live != nil { endLive() }
        recorder.cancel()
        if !agent.isRunning { dismissPill() }
        resolve(false)
    }

    /// Stops listening or acting. Nothing more runs, and a question that waits is answered no.
    func stop(_ reason: String) {
        clearDrawing(reason)
        stopEpoch += 1
        voice.stop()
        closeFollowUp()
        if recorder.isActive { recorder.cancel() }
        if live != nil, !mode.listens { endLive() }
        agent.stop(reason: reason)
        resolve(false)
        if !agent.isRunning { dismissPill() }
        marker.hide()
    }

    // MARK: Recording

    private func recorderState(_ state: SpokenMessageRecorder.State) {
        if state == .transcribing {
            transcribingSince = Date()
            let pause = config().desktopControl.agentEndPauseSeconds
            timing.add("listen", since: started, note: "includes the \(String(format: "%.1f", pause)) s end pause")
            timing.lastWord = Date().addingTimeInterval(-pause)
            model.mode = .working
            model.title = Self.gotIt
            refresh()
        }
        onStateChange()
    }

    private static let loadingSpeech = "Loading speech…"

    private func listening() {
        if !mode.isOn || agent.isRunning { armEscape() }
        model.mode = .listening
        // The speech model compiles on the first run after an install, which took minutes. Until it can transcribe, the pill says so
        // instead of looking as if it listened.
        let loading = liveWarming && !liveReady
        model.title = loading ? Self.loadingSpeech : "Listening…"
        model.detail = loading ? "Ready in a moment. What you say now is read once it is ready." : (pendingNotice ?? "")
        pendingNotice = nil
        model.offersSettings = false
        refresh()
    }

    private func recordingEnded() {
        escape = nil
        if !agent.isRunning, showsRecording { dismissPill() }
        onStateChange()
        // The recorder path records one request at a time: the mode listens again after it, also when nothing was said.
        rearm()
    }

    /// The pill still shows "Listening…" or "Got it…", so nothing came of the recording and the pill goes.
    private var showsRecording: Bool { model.mode == .listening || (model.mode == .working && model.title == Self.gotIt) }

    private static let gotIt = "Got it…"

    private func heard(_ text: String) {
        if let since = transcribingSince { timing.add("transcribe", since: since) }
        // The one-shot recording may have opened while a reply was still playing. Its words are never a request.
        if agent.echo.isEcho(text, from: started, to: Date(), path: "recorder") { return recordingEnded() }
        model.detail = text
        run(text, timing: timing)
    }

    /// Hands a transcript to the agent. The voice shortcut calls it, and so does the debug entry. The chat's `desktop_do` tool uses `runForChat` instead, and a later part's voice router will call this.
    func run(_ transcript: String, timing: DesktopTiming = DesktopTiming()) {
        guard let task = begin(transcript, timing: timing) else {
            fail("The desktop agent is busy.")
            return
        }
        Task { [weak self] in
            let result = await task.value
            self?.finished(result)
        }
    }

    /// The chat's `desktop_do` tool: runs a task like a spoken one and returns how it ended, or nil when a request or a recording is
    /// still going after 30 seconds. A live session that only waits for words is put aside: the follow-up listener keeps the microphone,
    /// so "stop" is heard. The pill, the marker, the questions, pausing and stopping are the shortcut's.
    func runForChat(_ task: String) async -> DesktopAgentResult? {
        let state = { [weak self] () -> DesktopChatTurn.State in
            guard let self else { return DesktopChatTurn.State(recording: true, listening: .talking, running: true) }
            let listening: DesktopChatTurn.Listening = self.live.map { $0.waitsForWords ? .waiting : .talking } ?? .none
            return DesktopChatTurn.State(recording: self.recorder.isActive, listening: listening, running: self.agent.isRunning)
        }
        guard let turn = await DesktopChatTurn.wait(state: state, now: { Date() }, sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) else { return nil }
        // Nothing awaits from here to `startedByChat`: the state just read stays true.
        let modeListened = mode.listens
        if turn == .runReplacingSession {
            live?.cancel()
            live = nil
            agent.discardUnrecordedActions()
            speechEnded()
        }
        // Set only once this call owns the request. A refused second call must not clear the flag of the request that is running.
        guard let running = begin(task, timing: DesktopTiming()) else { return nil }
        agent.startedByChat = true
        agent.requestFromUser = false
        defer { agent.startedByChat = false }
        let result = await withTaskCancellationHandler {
            await running.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.agent.stop(reason: "the chat request ended") }
        }
        let ending = DesktopChatTurn.ending(of: result, modeListened: modeListened, replacedSession: turn == .runReplacingSession,
                                            speakReplies: config().desktopControl.speakReplies)
        finished(ending.result)
        return ending.result
    }

    private func begin(_ transcript: String, timing: DesktopTiming, gate: DesktopActionGate? = nil) -> Task<DesktopAgentResult, Never>? {
        guard let task = agent.start(transcript: transcript, timing: timing, gate: gate) else { return nil }
        // Every request this controller starts is the user's voice, except the chat's, which `runForChat` marks right after.
        agent.requestFromUser = true
        clearDrawing("next request")
        if followUp != nil { micWindow.runStarted() }
        stepPresence = nil
        model.compact = false
        escRelease?.cancel()
        if mode.isOn { armEscape() }
        // "continue" goes on with the request that stopped, so a later "try again" must not run the word "continue" as a request.
        if !(DesktopResume.isContinue(transcript) && agent.canContinue) { requestText = gate == nil ? transcript : (live?.transcript ?? transcript) }
        // An early request, started while the user may still talk, leaves the pill on "Listening…": it moves on once the speech is final.
        if gate != nil, live?.isListening == true { return task }
        model.mode = .working
        model.title = "Working…"
        model.detail = gate == nil ? transcript : (live?.transcript ?? "")
        model.offersSettings = false
        refresh()
        return task
    }

    private func fail(_ message: String) {
        model.mode = .failed
        model.title = message
        model.detail = ""
        refresh()
        dismissPill(after: 6)
    }

    // MARK: The agent's state

    private func working(_ status: String) {
        // Until the speech is final the pill says "Listening…", then it only moves forward.
        if live?.isListening == true { return }
        guard model.mode == .working || model.mode == .paused else { return }
        model.title = status
        refresh()
    }

    private func agentState(_ state: DesktopAgent.State) {
        if state == .idle { removeMonitor() } else { installMonitor() }
        switch state {
        case .paused: model.mode = .paused
        case .confirming: model.mode = .asking
        case .thinking, .acting: if model.mode == .paused || model.mode == .asking { model.mode = .working }
        case .idle: break
        }
        refresh()
        onStateChange()
    }

    private func finished(_ result: DesktopAgentResult) {
        // The mode listens again after every request that leaves no open microphone: nothing heard, an early command, a request that
        // ran while a call had closed the microphone. `rearm` checks that nothing listens already.
        defer {
            // While the mode only listens, Esc is not held. Inside the window of a first Esc, its release task lets go.
            if mode.isOn, !agent.isRunning, !mode.escPending(at: Date()) { escape = nil }
            rearm()
        }
        stepPresence = nil
        marker.hide()
        drawingFinishedAt = Date()
        removeMonitor()
        if followUp != nil, !agent.isRunning { micWindow.runEnded(at: Date()) }
        // A sentence the model never read becomes the next request.
        if let leftover = agent.takeLeftover() { startFollowUpRequest(leftover) }
        switch result.kind {
        case .done:
            model.mode = .finished
        case .ignored:
            // Nothing came of it, so the microphone does not stay open with no pill to show its sign.
            closeFollowUp()
            dismissPill()
            return
        case .failed, .stopped, .declined:
            model.mode = result.kind == .failed ? .failed : .finished
        }
        // An early end has a short line for the title and the full account below it.
        model.title = result.headline ?? result.summary
        model.detail = result.headline == nil ? "" : result.summary
        model.canResume = result.resumable && result.kind == .failed
        model.step = nil
        model.offersSettings = result.summary == agent.missingKey
        model.compact = false
        refresh()
        speak(DesktopSpeechPolicy.line(for: result, speakReplies: config().desktopControl.speakReplies, quietReason: quietReason()))
        // The pill, with its microphone sign, stays for as long as the microphone is open.
        let shown: TimeInterval = mode.isOn ? 8 : (followUp != nil ? DesktopMicWindow.grace + 0.5 : 3.5)
        dismissPill(after: model.offersSettings ? 12 : (result.kind == .failed ? 8 : shown))
    }

    private func refresh() {
        idleTask?.cancel()
        updatePresence()
        pill.present(near: petFrame(), avoid: targetFrame)
        lantern.update(near: petFrame())
    }

    private func noteTarget(_ highlight: DesktopHighlight?) {
        guard case .outline(let rect)? = highlight?.shape else { targetFrame = nil; return }
        let height = NSScreen.screens.first?.frame.height ?? 0
        targetFrame = CGRect(x: rect.x, y: height - rect.y - rect.height, width: rect.width, height: rect.height)
    }

    /// What the agent is doing for the pet, the lantern and the capsule. Called whenever the pill changes.
    private func updatePresence() {
        let mode: DesktopPresence.Mode
        switch model.mode {
        case .listening: mode = .listening
        case .working: mode = .working
        case .paused: mode = .paused
        case .asking: mode = .asking
        case .finished: mode = .finished
        case .failed: mode = .failed
        }
        let presence = DesktopPresence.derive(mode: mode, starting: model.title == DesktopMicStart.startingTitle, gotIt: model.title == Self.gotIt,
                                              step: stepPresence, micOpen: model.micOpen)
        model.canRetry = presence == .failed && !requestText.isEmpty
        // "try again" is a command only while the Failed capsule offers it.
        agent.retryActive = model.canRetry
        guard presence != model.presence else { return }
        model.presence = presence
        onPresence(presence)
    }

    /// Hides the capsule and sends the pet back to what it was doing. Nothing runs afterwards: no timer, no display link.
    private func dismissPill(after seconds: TimeInterval = 0) {
        if mode.isOn {
            // Desktop mode never leaves: the capsule goes small and keeps showing that the microphone listens.
            idleTask?.cancel()
            if seconds <= 0 { return showIdleListening() }
            idleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if !Task.isCancelled { self?.showIdleListening() }
            }
            return
        }
        pill.dismiss(after: seconds)
        idleTask?.cancel()
        if seconds <= 0 { goIdle(); return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.goIdle() }
        }
    }

    private func goIdle() {
        model.compact = false
        model.canRetry = false
        model.canResume = false
        model.step = nil
        agent.retryActive = false
        // A pending "heard" clear must not redraw the capsule after it is gone.
        heardGeneration += 1
        lantern.hide()
        targetFrame = nil
        stepPresence = nil
        model.presence = .idle
        model.level = 0
        model.heard = ""
        model.correction = nil
        onPresence(.idle)
    }

    // MARK: Drawing

    private var drawLife: DesktopDrawLife?
    private var drawWatch: Task<Void, Never>?
    /// When the request that drew ended, so the hold starts after its answer is spoken.
    private var drawingFinishedAt: Date?

    /// The confirmation pill's area in screen points, which a drawing keeps out of.
    private func pillArea() -> [DesktopRect] {
        guard pill.panel.isVisible else { return [] }
        let frame = pill.panel.frame
        let height = NSScreen.screens.first?.frame.height ?? 0
        return [DesktopRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)]
    }

    /// The `draw` tool ran: show the shapes (or clear), and watch the window they are on. It never touches the microphone, the input guard
    /// or the request, so listening goes on.
    private func drawing(_ shapes: [DesktopDrawShape]?, window: DesktopRect?, app: String) {
        guard let shapes else { return clearDrawing("draw clear") }
        marker.drawShapes(shapes)
        drawLife = DesktopDrawLife(window: window, app: app)
        drawingFinishedAt = nil
        Self.log.notice("drawing shown: \(shapes.count) shapes")
        drawWatch?.cancel()
        drawWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.watchDrawing()
            }
        }
    }

    private func watchDrawing() async {
        guard var life = drawLife else { return }
        let now = Date()
        // The hold starts when the reply has been said, or 1.5 s after the request ended when nothing is spoken.
        if let ended = drawingFinishedAt, !agent.isRunning, !voice.isPlayingAudio, now.timeIntervalSince(ended) > 1.5 {
            life.answerEnded(at: now)
            drawLife = life
            drawingFinishedAt = nil
        }
        let probe = await agent.screen.frontWindowProbe()
        guard drawLife != nil, let reason = life.check(window: probe?.frame, frontApp: probe?.app, at: now) else { return }
        clearDrawing(reason.rawValue)
    }

    private func clearDrawing(_ reason: String) {
        drawWatch?.cancel()
        drawWatch = nil
        drawingFinishedAt = nil
        guard drawLife != nil || marker.isDrawing else { return }
        drawLife = nil
        marker.clearDrawing()
        Self.log.notice("drawing cleared: \(reason)")
    }

    // MARK: Questions

    /// Asks in the pill and listens for a spoken answer. A click on Yes, or a spoken yes, continues. Anything else cancels.
    /// Says a line with the voice mode's voice. The agent's own voice is remembered so it is never heard as a request.
    private func speak(_ line: String?) {
        guard let line, voice.isEnabled(), quietReason() == nil else { return }
        // The player writes the line into the echo guard when it starts reading and when it ends.
        voiceCut.newReply()
        voice.speak(line, id: UUID())
    }

    private var askedAt = Date()

    private func ask(_ question: String) async -> Bool {
        resolve(false)
        askedAt = Date()
        // A clip of the chat's answer that plays now waits until the question is answered. Pieces behind it wait through `holdsChatVoice`.
        sharing.questionAsked()
        speak(DesktopSpeechPolicy.question(question, speakReplies: config().desktopControl.speakReplies, quietReason: quietReason()))
        return await withCheckedContinuation { continuation in
            pending = continuation
            model.mode = .asking
            model.title = question
            model.detail = "Say yes, or click Yes."
            refresh()
            // With the microphone open, the spoken yes or no arrives as a sentence.
            if followUp == nil { answer.start() }
            pendingTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.answerTimeout * 1_000_000_000))
                if !Task.isCancelled { self?.resolve(false) }
            }
        }
    }

    private func resolve(_ yes: Bool) {
        guard let continuation = pending else { return }
        pending = nil
        sharing.questionResolved()
        pendingTimeout?.cancel()
        pendingTimeout = nil
        answer.cancel()
        model.mode = .working
        continuation.resume(returning: yes)
    }

    // MARK: The user's own input

    private func installMonitor() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.input(event) } // the handler runs on the main thread
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        lastMouse = nil
    }

    private func input(_ event: NSEvent) {
        // A drag the agent posts itself carries a marker, and `agent.receive` ignores it.
        let userData = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
        let own = userData == DesktopInputGuard.ownEventMarker
        switch event.type {
        case .keyDown:
            agent.receive(.key(code: event.keyCode), userData: userData)
        case .mouseMoved:
            if own {
                lastMouse = nil // the pointer is put back after a drag, so the next real move must not count as a long jump
                agent.receive(.mouseMoved(distance: 0), userData: userData)
                return
            }
            let point = NSEvent.mouseLocation
            let distance = lastMouse.map { hypot(point.x - $0.x, point.y - $0.y) } ?? 0
            lastMouse = point
            agent.receive(.mouseMoved(distance: distance), userData: userData)
        case .scrollWheel:
            agent.receive(.scroll, userData: userData)
        default:
            agent.receive(.mouseDown, userData: userData)
        }
    }

    // MARK: Debug entry

    /// Launched with `--desktop-agent-debug`, any local process can post the distributed notification `com.ironpet.desktop-agent.run`
    /// with a transcript as its object, and the agent runs it as if it had been spoken. This is how the timing table is checked without
    /// a microphone. It stays off in a normal launch, since any local process could post it.
    static var debugEntryEnabled: Bool { CommandLine.arguments.contains("--desktop-agent-debug") }

    /// Plays a 16 kHz WAV into a live session at speaking speed, then two seconds of silence, so the live rows of the timing table can be
    /// checked without a microphone. Waits for Parakeet to load first, which compiles the model on the first run.
    private func runLiveWAV(path: String) {
        guard live == nil, !recorder.isActive, !agent.isRunning, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let samples = WAV.floatSamples(of: data)
        guard !samples.isEmpty else { return }
        Task { [weak self] in
            guard let self, let engine = OnDeviceSpeech.shared.engine as? FluidSpeechEngine else { return }
            if !liveReady {
                liveReady = (try? await engine.warmUpLive()) != nil
                guard liveReady else { return }
            }
            started = Date()
            timing = DesktopTiming(started: started)
            let session = makeLiveSession()
            listening()
            session.start()
            let chunk = 1_600
            let padded = samples + [Float](repeating: 0, count: 32_000)
            for offset in stride(from: 0, to: padded.count, by: chunk) {
                guard live === session, session.isListening else { return }
                session.feed(Array(padded[offset..<min(offset + chunk, padded.count)]))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func installDebugEntry() {
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.ironpet.desktop-agent.run"), object: nil, queue: .main) { [weak self] note in
            let text = note.object as? String ?? ""
            MainActor.assumeIsolated { // the handler runs on the main thread
                guard let self else { return }
                self.started = Date()
                self.timing = DesktopTiming(started: self.started)
                self.run(text, timing: self.timing)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.ironpet.desktop-agent.live"), object: nil, queue: .main) { [weak self] note in
            let path = note.object as? String ?? ""
            MainActor.assumeIsolated { // the handler runs on the main thread
                self?.runLiveWAV(path: path)
            }
        }
        Self.log.notice("Desktop agent debug entry on: post com.ironpet.desktop-agent.run with a transcript, or com.ironpet.desktop-agent.live with the path of a 16 kHz WAV.")
    }
}
