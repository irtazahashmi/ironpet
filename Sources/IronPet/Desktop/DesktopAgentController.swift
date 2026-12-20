import AppKit
import Carbon
import Combine
import IronPetCore
import IronPetKit

/// The desktop agent's shortcut on the Mac. One press records a request, the transcript goes straight to `DesktopAgent` and the agent
/// carries it out on screen. It is separate from the chat: no chat turn, no agent process. While it works, the avatar shows its state and
/// a card next to it asks before anything risky, the marker shows where it acts, the user's own keyboard or mouse pauses it, and Esc
/// twice stops it.
@MainActor
final class DesktopAgentController {
    let recorder = SpokenMessageRecorder()
    let agent: DesktopAgent

    let model = DesktopAvatarModel()
    private lazy var cardPanel = DesktopCardPanel(model: model)
    /// The chip of the running task, by the helper and below any card. Its x stops the task; desktop mode stays on.
    private lazy var chipPanel = DesktopCardPanel(model: model, onClose: { [weak self] in self?.taskChipClosed() }, role: DesktopCardPanel.chipRole)
    private var chipTask: DesktopTask?
    private var chipTimer: Task<Void, Never>?
    let marker = DesktopMarker()
    private let ink = DesktopInk()
    lazy var avatar = DesktopAvatarPanel(model: model)
    /// The avatar is hopping back into the pet, so nothing shows it again until it has gone.
    private var avatarLeaving = false
    /// The user closed the helper (the x) or the main agent did (`desktop_helper_stop`). It stays hidden until the next request.
    private var dismissal = DesktopHelperDismissal()
    /// Desktop mode was turned off and nothing has started since: no flame, no label and no avatar show, only the off notice by the pet
    /// (`DesktopHelperVisibility`, S282). A new request or the mode coming on again clears it.
    private var modeOffHides = false
    private func helperRequestStarted() {
        dismissal.requestStarted()
        modeOffHides = false
    }
    /// Whether the avatar may show now: the look allows it, the user did not close it, and the mode was not just turned off.
    private var avatarMayShow: Bool { dismissal.showsAvatar(look: model.look) && !modeOffHides }
    /// The Done look plays before an open microphone shows the Listening look.
    private var playingDone = false
    /// The frame of the element being acted on (Cocoa coordinates), so the card stays off it.
    private var targetFrame: CGRect?
    /// Records the spoken yes or no to a question.
    private let answer = SpokenMessageRecorder()
    private let transport = URLSessionDesktopTransport()
    private let keys: () -> BuiltinAgentKeys
    private let codex = DesktopCodexServer(launcher: ProcessDesktopCodexLauncher())
    private let config: () -> Config
    /// Builds the model for the provider chosen in Settings. Reads the keys when it is used, so a key saved later works.
    private var providers: DesktopProviders { DesktopProviders(keys: keys(), transport: transport, codex: codex) }

    /// The pet's frame, to place the avatar and its card next to it.
    var petFrame: () -> CGRect = { .zero }
    /// The pet's frame at the last placement of the helper, so a drag is noticed.
    private var lastPetFrame = CGRect.null
    /// Opens Settings on the page with the model key.
    var openSettings: () -> Void = {}
    /// Why the pet must not listen right now ("a call", "a meeting recording"), or nil.
    var quietReason: () -> String? = { nil } {
        didSet {
            recorder.quietReason = quietReason
            answer.quietReason = quietReason
        }
    }
    /// What would turn desktop mode off right now, with the apps that hold the microphone for a call. The mode watch feeds it to
    /// `DesktopQuietWatch`, which waits 4 s for a call.
    var desktopQuiet: () -> DesktopQuiet? = { nil }
    private var quietWatch = DesktopQuietWatch()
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
    private lazy var bargeIn = DesktopBargeInDriver(
        player: VoiceBargePlayer(voice: voice), chat: ChatBargeAdapter(sharing: sharing),
        log: { Self.log.notice("\($0)") })
    /// The mode turned on or off. The app uses it so that voice mode and desktop mode never both hold the microphone.
    var onModeChange: (Bool) -> Void = { _ in }
    /// Voice mode holds the microphone, so desktop mode turns off.
    var voiceModeActive: () -> Bool = { false }
    /// Ends voice mode, so desktop mode can take the microphone.
    /// The request as said, for recognising a spoken correction.
    private var requestText = ""
    private var idleTask: Task<Void, Never>?
    private var smoother = DesktopLevelSmoother()
    private var lastLevelAt = Date.distantPast
    /// When the open microphone last delivered a buffer, and when it opened. The watchdog reads them (S106).
    private var lastSampleAt: Date?
    private var micOpenedAt: Date?
    private var micWatchdog = DesktopMicWatchdog()
    private var micWatch: Task<Void, Never>?
    /// Counts the stops (Esc, the shortcut, the x). A follow-up request that waited for the old run to end checks it before it starts.
    private var stopEpoch = 0
    /// The sentences of the open microphone go through the voice gate one after another, so a slow model answer never reorders them.
    private var sentenceTask: Task<Void, Never>?
    /// When the bench last saw a sentence and a stop, in seconds since 1970. For the stop timing of test 25.
    private var benchHeardAt = 0.0
    private var benchStoppedAt = 0.0
    /// The commands shown as his words and how each ended (part AM).
    private var commands = DesktopCommandLifecycle()
    /// Parakeet is loaded, so a press can listen live. False until the first warm-up ends, since the first load compiles the model.
    private var liveReady = false
    private var liveWarming = false
    private static let log = Log(subsystem: "com.ironpet", category: "desktop-agent")
    /// The screen stream of the helper's model loop. It starts with a task and stops in `endRequest`, which every end reaches.
    var screenFeed: LiveScreenFeed?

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

    /// Saves or clears the flame's resting spot in the config (part AR). The app passes the config store's update; tests pass nothing.
    private let saveFlameHome: (DesktopFlameHome?) -> Void

    init(screen: DesktopScreen, keys: @escaping () -> BuiltinAgentKeys, config: @escaping () -> Config,
         saveFlameHome: @escaping (DesktopFlameHome?) -> Void = { _ in }) {
        self.keys = keys
        self.config = config
        self.saveFlameHome = saveFlameHome
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [weak screen] in screen?.appExists($0) ?? false }))
        agent.fastPath.appNameContinues = { [weak screen] in screen?.appNameContinues($0) ?? false }
        agent.fastPath.removesFillers = { [weak self] in self?.config().voice.removeFillerWords ?? true }
        agent.frameSaverProvider = { [weak self] in
            guard let self else { return nil }
            return self.currentFrameSaver(setting: self.config().desktopControl.saveFramesFolder)
        }
        wire()
        avatar.dragAllowed = { [weak self] in
            guard let self else { return false }
            return self.avatarMayShow && !self.avatarLeaving && self.flame.canDrag(taskRunning: self.agent.isRunning)
        }
        avatar.onDrop = { [weak self] center in self?.flameDropped(center) }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncHome(); if self?.avatar.isVisible == true { self?.refresh() } }
        }
    }

    private var screenObserver: NSObjectProtocol?

    /// The saver of the pictures the model gets: `IRONPET_SAVE_FRAMES` when it is set, otherwise the folder of the setting
    /// `desktopControl.saveFramesFolder`. Nil when both are empty or unusable. Any build saves, not only a dev build.
    static func frameSaver(setting: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> DesktopFrameSaver? {
        guard let folder = DesktopFrameSaver.folder(setting: setting, environment: environment) else { return nil }
        return DesktopFrameSaver(folder: folder, png: { png($0) })
    }

    /// A picture as PNG bytes. Nil when the bytes are not an image.
    nonisolated static func png(_ picture: DesktopPicture) -> Data? {
        guard let source = CGImageSourceCreateWithData(picture.data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private var cachedSaver: (key: String, saver: DesktopFrameSaver?)?

    /// The saver for the current setting, made again only when the folder changes, so the old frames are pruned when it turns on.
    func currentFrameSaver(setting: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> DesktopFrameSaver? {
        let key = (environment[DesktopFrameSaver.variable] ?? "") + "\u{0}" + setting
        if let cachedSaver, cachedSaver.key == key { return cachedSaver.saver }
        let saver = Self.frameSaver(setting: setting, environment: environment)
        cachedSaver = (key, saver)
        return saver
    }

    private func wire() {
        for recorder in [recorder, answer] {
            recorder.microphoneAllowed = { await VoiceController.microphoneAllowed() }
            recorder.makeMic = { ConversationMic() }
            recorder.endsAfterMessage = true
            recorder.endPauseSeconds = { [weak self] in self?.config().desktopControl.agentEndPauseSeconds ?? Config.DesktopControl.defaultAgentEndPauseSeconds }
        }
        model.onClose = { [weak self] in _ = self?.closeHelper(.closeButton) }
        recorder.onStarted = { [weak self] in self?.listening() }
        recorder.onEnded = { [weak self] in self?.recordingEnded() }
        recorder.onStartFailed = { [weak self] in self?.settle() }
        recorder.onMessage = { [weak self] text in self?.heard(text) }
        recorder.onFailure = { [weak self] message in self?.fail(message) }
        // The helper's question card is the state the voice gate reads: a reply while it shows skips the gate.
        model.$card.sink { [weak self] card in self?.agent.questionOpen = card?.kind == .question }.store(in: &cancellables)
        recorder.$state.removeDuplicates().sink { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.recorderState(state) } } // the handler runs on the main thread
        }.store(in: &cancellables)
        answer.onMessage = { [weak self] text in
            guard let self else { return }
            // The chat's read-aloud can play while a question waits, so a yes that is part of its voice is not an answer.
            if DesktopAnswer.isYes(text), self.agent.echo.isEcho(text, from: self.askedAt, to: Date(), path: "answer") { return self.resolve(false) }
            self.resolve(DesktopAnswer.isYes(text))
        }
        answer.onEnded = { [weak self] in self?.resolve(false) }
        answer.onFailure = { _ in }

        agent.makeProvider = { [weak self] in self?.makeProvider() }
        agent.confirm = { [weak self] question in await self?.ask(question) ?? false }
        agent.dismissConfirmation = { [weak self] in self?.resolve(false, ended: true) }
        agent.showMarker = { [weak self] point in if let point { self?.flameFlies(toTopLeft: point) } }
        agent.showTarget = { [weak self] highlight in
            self?.marker.show(highlight)
            self?.noteTarget(highlight)
        }
        agent.writeLog = { Self.log.notice($0) }
        if let service = agent.screen as? ServiceDesktopScreen {
            service.drawSink = { [weak self] shapes, message, window, app in
                MainActor.assumeIsolated { self?.drawing(shapes, message: message, window: window, app: app) } // ServiceDesktopScreen is main-actor, so this runs on the main thread
            }
            service.drawAvoid = { [weak self] in MainActor.assumeIsolated { self?.cardArea() ?? [] } } // called from the main-actor screen
        }
        agent.onStatus = { [weak self] status in self?.working(status) }
        agent.onCostNotice = { [weak self] text in self?.costNotice(text) }
        agent.onTask = { [weak self] task in self?.taskChanged(task) }
        agent.onStatusState = { [weak self] state in self?.statusState(state) }
        agent.onHeard = { [weak self] text in self?.statusState(.heard(text)) }
        // A text counts as shown once the marker drew it, so one that had nowhere to hang from is drawn at the next chance.
        marker.onStatusDrawn = { [weak self] text in self?.statusDrawn(text) }
        agent.onPresence = { [weak self] presence in
            self?.stepPresence = presence
            self?.refresh()
        }
        agent.onState = { [weak self] state in self?.agentState(state) }
        // Thinking is the number of model requests in flight, so it follows them, not the state the agent sets at the start of a task.
        agent.onRequesting = { [weak self] _ in
            guard let self else { return }
            model.thinking = agent.showsThinking
            refresh()
        }
        agent.onWaiting = { [weak self] waiting in self?.model.waiting = waiting; self?.refresh() }
        model.onYes = { [weak self] in self?.resolve(true) }
        model.onNo = { [weak self] in self?.resolve(false) }
        model.onSettings = { [weak self] in
            self?.openSettings()
            self?.clearCard(.closed)
        }
        model.onCloseCard = { [weak self] in self?.cardClosed() }
        ink.onMessageClosed = { [weak self] marksLeft in self?.messageClosed(marksLeft) }
        agent.onBargeIn = { [weak self] in
            self?.bargeIn.confirmed()
            self?.voice.stop()
            self?.sharing.userWordsHeard(isEcho: false)
        }
        agent.locked = { WakeWordController.screenLocked() }
        agent.modeOn = { [weak self] in self?.mode.isOn == true }
        agent.taskLimit = { [weak self] in self?.config().desktopControl.taskLimit ?? DesktopTaskLimit() }
        agent.effortSettings = { [weak self] in
            let control = self?.config().desktopControl ?? Config.DesktopControl()
            return (min(control.agentEffort, control.agentEffortMax), control.agentEffortMax)
        }
        agent.onCountdown = { [weak self] value in
            guard let self, self.model.countdown != value else { return }
            self.model.countdown = value
            if self.model.mode == .working { self.refresh() }
        }
        // Every voice player writes what it says into the shared guard, so the chat's read-aloud and spoken updates are covered too.
        agent.echo = .shared
        agent.echo.log = { Self.log.notice($0) }
    }

    /// "try again" or "continue", said while the Failed look shows.
    private func retry() {
        guard !requestText.isEmpty else { return }
        // A request that stopped part way goes on from there. Running it again would repeat the steps that are done.
        startFollowUpRequest(model.canResume && agent.canContinue ? "continue" : requestText)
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
        if mode.isOn { return turnModeOff(.shortcut) }
        // The microphone is open for a follow-up and nothing runs: the shortcut closes it.
        if followUp != nil, !agent.isRunning { return closeFollowUp() }
        // A second press while listening live takes what was said as final, and the request starts at once.
        if let live, live.isListening { return live.endNow() }
        if agent.isRunning { return stop("shortcut", by: .shortcut) }
        if recorder.isActive { return recorder.press() }
        turnModeOn()
    }

    /// The shortcut turns desktop mode on when the microphone can listen live. Without live transcription it is one request per press, as before.
    private func turnModeOn() {
        guard config().desktopControl.enabled, listenMode() == .live else {
            return startListening()
        }
        // Voice mode holds the microphone: starting desktop mode ends it.
        helperRequestStarted()
        mode.turnOn()
        quietWatch.reset()
        micWindow.persistent = true
        model.modeOn = true
        statusStep = nil
        avatarLeaving = false
        idleTask?.cancel()
        model.companion = config().desktopControl.companion
        flameSide = nil
        syncHome()
        flame.show(rest: restCenter())
        avatar.show(near: petFrame(), popped: true)
        applyFlame(animated: false)
        onModeChange(true)
        startModeWatch()
        startListening()
    }

    /// Only the shortcut, Esc twice or the Off control (or voice mode) turns it off. It closes the microphone and stops what runs.
    /// Every call logs the reason, and a reason the user did not cause shows a notice by the pet.
    func turnModeOff(_ reason: DesktopModeOffReason, detail: String = "", alreadyOff: Bool = false) {
        // Every request is logged before any guard, so a mode that did not turn off leaves a line too.
        guard DesktopModeOffPolicy.allows(reason) else {
            Self.log.notice("Desktop mode off refused: \(reason.tag)")
            return
        }
        // A request that ran when the mode went off is part of what the notice says, even when the user turned the mode off.
        let taskRunning = agent.isRunning
        flameGone()
        screenFeed?.taskEnded()
        screenFeed?.modeTurnedOff()
        // `DesktopMode.esc` ends the mode itself on the second Esc, and the controller still has to close what it holds.
        guard mode.isOn || alreadyOff else {
            Self.log.notice("Desktop mode off requested: \(reason.tag), already off")
            return
        }
        Self.log.notice(reason.logLine(detail: detail))
        mode.turnOff()
        sentenceTask?.cancel()
        agent.triggers?.clearSession()
        micWindow.persistent = false
        model.modeOn = false
        hideHelperForModeOff()
        modeWatch?.cancel()
        modeWatch = nil
        escRelease?.cancel()
        escRelease = nil
        voice.stop()
        stop(reason.tag, by: .modeOff(reason))
        closeFollowUp(force: true)
        if live != nil { endLive() }
        stopLiveMic(force: true)
        // Esc goes back to the other apps, also when no microphone was open to release it.
        escape = nil
        onModeChange(false)
        idleTask?.cancel()
        model.result = nil
        clearCard(.cleared)
        _ = endRequest(.modeOff(reason, taskRunning: taskRunning))
        // The off notice stays by the pet with no flame, also when the avatar was not on screen to leave.
        if !avatar.isVisible { presentHeldCard() }
        leaveAvatar()
        agent.clearCaptures()
    }

    /// While the mode is on: voice mode taking the microphone turns it off, and so does a call, a meeting recording or a locked screen.
    /// It stays off after they end. Half a second is fast enough for either and runs only while the mode is on.
    private func startModeWatch() {
        modeWatch?.cancel()
        modeWatch = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.mode.isOn else { return }
                let quiet: DesktopQuiet? = self.voiceModeActive() ? .voiceMode : self.desktopQuiet()
                if let reason = self.quietWatch.feed(quiet, at: Date()) { return self.turnModeOff(reason) }
                if self.checkMic() == .fail { return }
                ticks += 1
                if ticks % 2 == 0 { self.checkHelperShows() }
            }
        }
    }

    /// The watchdog's verdict for the open microphone. A silent microphone is restarted once; a second silence is reported (S106).
    @discardableResult
    private func checkMic() -> DesktopMicWatchdog.Verdict {
        let verdict = micWatchdog.check(open: liveMic != nil, openedAt: micOpenedAt, lastSample: lastSampleAt, at: Date())
        switch verdict {
        case .ok:
            break
        case .restart:
            Self.log.notice("Microphone delivered no sound for 2 s, restarting")
            liveMic?.restartNow()
        case .fail:
            Self.log.notice("Microphone delivered no sound after a restart")
            if mode.isOn {
                modeFailed(.micStalled)
                endLive()
            } else {
                endLive()
                _ = endRequest(.error("The microphone stopped delivering sound. Check the input device."))
            }
        }
        return verdict
    }

    /// The flame must show while the mode is on. When it is missing and nothing explains it, log the state and show it again (S107).
    private func checkHelperShows() {
        guard DesktopHelperInvariant.missing(modeOn: mode.isOn, dismissed: dismissal.dismissed, avatarVisible: avatar.isVisible, leaving: avatarLeaving) else { return }
        let card = model.card.map { String(describing: $0.kind) } ?? "none"
        Self.log.notice("The helper was missing while desktop mode was on: look \(model.look), presence \(model.presence), leaving \(avatarLeaving), card \(card), micLive \(model.micLive).")
        refresh()
    }

    /// The ring follows the microphone wherever it changes, not only in `refresh` (S106).
    private func syncMic() {
        model.micLive = liveMic != nil
        model.micOpen = followUp != nil
        if liveMic == nil, followUp == nil {
            smoother.reset()
            model.level = 0
        }
    }

    /// The microphone cannot be used, so the mode does not keep trying: it turns off and the failure card says why.
    /// `shows` is false when the caller shows its own failure card next.
    private func modeFailed(_ reason: DesktopModeOffReason, shows: Bool = true) {
        guard DesktopModeOffPolicy.allows(reason) else {
            Self.log.notice("Desktop mode off refused: \(reason.tag)")
            return
        }
        flameGone()
        screenFeed?.taskEnded()
        guard mode.isOn else {
            Self.log.notice("Desktop mode off requested: \(reason.tag), already off")
            return
        }
        Self.log.notice(reason.logLine())
        mode.turnOff()
        agent.triggers?.clearSession()
        micWindow.persistent = false
        model.modeOn = false
        hideHelperForModeOff()
        modeWatch?.cancel()
        modeWatch = nil
        escRelease?.cancel()
        escRelease = nil
        voice.stop()
        stopLiveMic(force: true)
        onModeChange(false)
        if shows { _ = endRequest(.modeOff(reason, taskRunning: agent.isRunning)) }
    }

    /// Desktop mode waits for the next request: the avatar shows the Listening look.
    private func showListening() {
        guard mode.isOn || followUp != nil else { return goIdle() }
        model.mode = .listening
        model.title = "Listening"
        model.detail = ""
        refresh()
        // After `refresh()`, which sets the pet's resting point the label hangs from.
        if !cardHolding { statusState(.listening) }
    }

    private func armEscape() {
        guard escape == nil else { return }
        escape = ShortcutKeys.hotKey("listening.stopDesktopAgent", hotKeyID: Self.escapeHotKeyID) { [weak self] in
            MainActor.assumeIsolated { self?.escapePressed() } // the handler runs on the main thread
        }
    }

    /// With desktop mode on, one Esc stops the task and a second within a moment turns the mode off. Esc is held only while there is a
    /// task to stop (and for that moment), so it is not taken from other apps while the mode only listens.
    private func escapePressed() {
        // The helper's own Esc (it closes a menu with one) must not stop its request or count towards turning the mode off.
        if DesktopOwnInput.shared.isOwn(keyCode: UInt16(kVK_Escape)) { return }
        // Ink on screen and nothing else to stop: this Esc only clears the ink. It does not count towards turning the mode off.
        if inkShowing, !agent.isRunning, pending == nil {
            clearDrawing("Esc")
            return
        }
        guard mode.isOn else { return stop("Esc", by: .esc) }
        switch mode.esc(at: Date()) {
        case .off: turnModeOff(.escTwice, alreadyOff: true)
        case .stopTask:
            stop("Esc", by: .esc)
            escRelease?.cancel()
            escRelease = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((DesktopMode.escWindow + 0.1) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.escRelease = nil
                // A task that still runs releases Esc when it ends (`finished`).
                guard !self.agent.isRunning, self.pending == nil, !self.inkShowing else { return }
                self.escape = nil
            }
        }
    }

    private var engine: DesktopSTT.Engine { DesktopSTT.engine(for: config().desktopControl) }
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
        return DesktopListenMode.choose(actWhileTalking: config().desktopControl.actWhileTalking, parakeetLoaded: liveReady)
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
        helperRequestStarted()
        started = Date()
        timing = DesktopTiming(started: started)
        transcribingSince = nil
        applyTranscriptionChoice()
        let hasKey = DesktopSpeechKey.load(picked: APIKeys.live.selectedValue(for: .desktopSpeech), voiceKey: voiceKey) != nil
        if let problem = DesktopSTT.problem(engine, parakeet: parakeetState, hasKeyIfRequired: hasKey), case .server = engine {
            modeFailed(.liveUnavailable, shows: false)
            return fail(problem)
        }
        switch listenMode() {
        case .live: startLive()
        case .recorder:
            pendingNotice = DesktopSTT.pillNotice(engine, parakeet: parakeetState)
            // Live transcription went away while the mode was on: the mode cannot listen, so it ends and this is one request.
            if mode.isOn { modeFailed(.liveUnavailable) }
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
        guard !liveReady, !liveWarming, config().desktopControl.enabled,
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
        guard !micWarmed, config().desktopControl.enabled, config().desktopControl.actWhileTalking else { return }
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

    /// With the mode on, the last 0.5 s of the open microphone is kept for the next session (part AL).
    private func keepPreRoll(_ samples: [Float]) {
        if mode.isOn { preRoll.push(samples) } else { preRoll.clear() }
    }

    private func startLive() {
        if let reason = quietReason() {
            // With the mode on, the mode watch decides: a call must hold the microphone for 4 s before the mode turns off.
            if !mode.isOn { fail("Voice doesn't listen during \(reason).") }
            return
        }
        let session = makeLiveSession()
        micStart = DesktopMicStart()
        if mode.isOn, liveMic != nil {
            // One microphone for the whole mode: the next session starts on it and the ring never goes away (S106). It starts with the
            // last 0.5 s of audio, so words said between two sessions are not lost (S316).
            session.start()
            let earlier = preRoll.take()
            if !earlier.isEmpty { session.feed(earlier) }
            return
        }
        startingMic()
        let permissionAsked = Date()
        Task { [weak self] in
            let allowed = await VoiceController.microphoneAllowed()
            if allowed, let self { self.micStart.permissionChecked(timing: self.timing, since: permissionAsked) }
            guard allowed else {
                self?.modeFailed(.micFailed("microphone access is off"), shows: false)
                self?.endLive()
                self?.fail("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.")
                return
            }
            guard let self, self.live === session else { return }
            let mic = LiveDesktopMic(voiceProcessing: chatVoice.canSpeak())
            mic.onSamples = { [weak self] samples in
                // The sink is read when the samples arrive: the mic outlives the session that started it.
                self?.keepPreRoll(samples)
                self?.firstAudio()
                self?.micLevel(samples)
                if let followUp = self?.followUp { followUp.feed(samples) } else { self?.live?.feed(samples) }
            }
            mic.onFailure = { [weak self] message in
                self?.modeFailed(.micFailed(message), shows: false)
                self?.endLive()
                self?.fail(message)
            }
            let micBegan = Date()
            do { try mic.start() } catch {
                modeFailed(.micFailed("the microphone would not start"), shows: false)
                endLive()
                fail("The microphone would not start. Check the input device and try again.")
                return
            }
            liveMic = mic
            micOpenedAt = Date()
            lastSampleAt = nil
            micWatchdog = DesktopMicWatchdog()
            syncMic()
            refresh()
            micStart.micStarted(timing: timing, began: micBegan)
            session.start()
        }
    }

    /// The shortcut was pressed and the microphone is starting. Esc works.
    private func startingMic() {
        if !mode.isOn || agent.isRunning { armEscape() }
        model.mode = .working
        model.title = micStart.title
        model.detail = ""
        refresh()
    }

    /// Called for every buffer of the open microphone. The first one is the moment the avatar may show that it listens.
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
            // The user talks on, so the avatar goes back to listening.
            self?.model.mode = .listening
            self?.model.title = "Listening…"
            self?.refresh()
        }
        session.isAnswer = { [weak self] words in self?.agent.mainAnswer(for: words) != nil }
        session.onAnswer = { [weak self] words in self?.sentence(words, heardAt: Date()) }
        session.onCaption = { [weak self] words in
            self?.model.detail = words
            self?.captionShown(words)
        }
        session.onFirstWords = { [weak self] in self?.sharing.userWordsHeard(isEcho: false) }
        session.onPartial = { [weak self] text, echoLikely, chunkStart, decodeEnd in
            guard let self else { return }
            let before = self.bargeIn.timing
            self.bargeIn.partial(text, echoLikely: echoLikely, chunkStart: chunkStart, decodeEnd: decodeEnd)
            if let stopped = self.bargeIn.timing, stopped != before {
                self.timing.add("barge-in", ms: Double(stopped.totalMs), note: "recognition \(stopped.recognitionMs) ms, echo check \(stopped.echoCheckMs) ms, stop \(stopped.stopMs) ms")
            }
        }
        session.onSpeechEnd = { [weak self] in self?.speechEnded() }
        session.onFinish = { [weak self] result in self?.liveFinished(result) }
        return session
    }

    // MARK: Commands shown and what became of them (part AM)

    /// A transcript is on the card as his command. It gets one end: sent, or "Not sent: <reason>".
    private func captionShown(_ words: String) {
        guard !words.isEmpty else { return }
        commands.show(words, at: Date())
    }

    /// Gives the shown command its end, and says it on the card and in the Helper log.
    private func commandEnded(_ outcome: DesktopCommandLifecycle.Outcome) {
        guard let command = commands.resolve(outcome, at: Date()) else { return }
        report(command)
    }

    private func report(_ command: DesktopCommandLifecycle.Command) {
        agent.writeLog(DesktopCommandLifecycle.logLine(command))
        if case .notSent(let reason)? = command.outcome {
            model.detail = DesktopCommandLifecycle.notSentText(reason)
            refresh()
        }
    }

    /// Starts the model request of a live session. A request the user cut short can still be winding down, so this waits for it.
    private func startHeldRequest(_ text: String, gate: DesktopActionGate) async -> DesktopAgentResult {
        commands.finalised(at: Date())
        for _ in 0..<100 where agent.isRunning && !gate.dropped { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard !gate.dropped else {
            commandEnded(.notSent(.keptTalking))
            return DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.")
        }
        // The first sentence of the session goes through the voice gate too. A noise is no request, and the session ends as it does for
        // any sentence the helper did not hear as one.
        guard await agent.gateRequest(text) else {
            commandEnded(.notSent(gate.dropped ? .keptTalking : .noise))
            _ = await gate.wait()
            return DesktopAgentResult(kind: .ignored, path: gate.dropped ? "dropped" : "voice gate", summary: "Heard no request.")
        }
        guard let task = begin(text, timing: timing, gate: gate) else {
            commandEnded(.notSent(.busy))
            return DesktopAgentResult(kind: .failed, path: "error", summary: "The desktop agent is busy.")
        }
        commandEnded(.sent)
        return await task.value
    }

    private func stopLiveMic(force: Bool = false) {
        // Desktop mode keeps one microphone open until the mode turns off.
        if mode.isOn, !force { return }
        liveMic?.stop()
        liveMic = nil
        syncMic()
        if !mode.isOn, !inkShowing { escape = nil }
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
        listener.taskRunning = { [weak self] in self?.agent.isRunning ?? false }
        listener.onSpeaking = { [weak self] speaking in self?.agent.speechInProgress = speaking }
        followUp = listener
        syncMic()
        micWindow.runStarted()
        listener.start()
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
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, let listener = self.followUp else { return }
                ticks += 1
                // Outside the mode the mode watch is not running, so the silent-microphone check runs here once a second.
                if !self.mode.isOn, ticks % 4 == 0, self.checkMic() == .fail { return }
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
        syncMic()
        stopLiveMic()
        if model.card?.kind == .question { clearCard(.timedOut) }
        if !agent.isRunning, !mode.isOn, model.mode == .finished || model.mode == .listening || model.title == Self.gotIt { settle() } else { refresh() }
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
        bargeIn.sound(rms: rms, seconds: seconds)
    }

    /// The loudness of a chunk, for the avatar's ring. At most about 30 times a second, and only while the microphone is open.
    private func micLevel(_ samples: [Float]) {
        lastSampleAt = Date()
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
        benchHeardAt = Date().timeIntervalSince1970
        let previous = sentenceTask
        sentenceTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let heard = await self.agent.hearGated(text, heardAt: heardAt, path: "sentence")
            self.handleHeard(heard, text: text)
        }
    }

    private func handleHeard(_ heard: DesktopHeard, text: String) {
        // A question the helper left on its card is answered, or no longer the point, once the user says the next sentence.
        if heard != .ignored {
            sharing.userWordsHeard(isEcho: false)
            if model.card?.kind == .question { clearCard(.replaced) }
        }
        if heard == .queued {
            stepPresence = DesktopCorrection.make(request: requestText, correction: text) == nil ? .changingCourse : .correction
            refresh()
        }
        switch heard {
        case .retry: retry()
        case .answered(let yes): resolve(yes)
        case .toMain(let answer): answerMain(answer)
        case .stopped(let rest): if !rest.isEmpty { replaceRequest(rest) }
        case .replace(let task): replaceRequest(task)
        case .notSent(let reason):
            Self.log.notice("Heard words not sent: \(reason)")
            commandEnded(.notSent(.tooMany))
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

    /// Desktop mode listens again in the same call that handles a task's end (part AL). `DesktopMicRoute` says whether a listener is
    /// open already; when none is, the next live session starts now on the mode's open microphone and gets the last 0.5 s of audio, so
    /// nothing sleeps or polls between the end and the next session. The part AB end check is part of the task: the end arrives after it.
    private func rearm() {
        switch DesktopMicRoute.consumer(modeOn: mode.listens, taskRunning: agent.isRunning,
                                        followUpOpen: followUp != nil, liveOpen: live != nil) {
        case .none, .followUp, .live: return
        case .startLive:
            startListening()
            if let line = listenTiming.listening(at: Date()) {
                timing.add("listening again", ms: Double(line.ms), note: "")
                Self.log.notice("\(line.line)")
            }
        }
    }
    /// The pre-roll the new session starts with, and the end it measures from.
    private var preRoll = DesktopPreRoll()
    private var listenTiming = DesktopListenTiming()

    /// The live request ended: with early actions only, with the model's result, or with nothing heard.
    private func liveFinished(_ result: DesktopAgentResult) {
        // A command shown and not yet ended when its session ends: the session says why, or the net below closes it.
        commands.finalised(at: Date())
        if commands.hasOpen {
            switch result.kind {
            case .ignored:
                switch result.path {
                case "dropped": commandEnded(.notSent(.keptTalking))
                case "voice gate", "ignored": commandEnded(.notSent(.noise))
                default: commandEnded(.sent)
                }
            case .done, .failed, .stopped, .declined: commandEnded(.sent)
            }
        }
        for command in commands.expire(at: Date()) { report(command) }
        let session = live
        live = nil
        if followUp == nil { stopLiveMic() }
        if session != nil, !agent.isRunning, result.path.hasPrefix("live") { agent.logLive(timing, request: session?.transcript ?? "", result: result) }
        finished(result)
        onStateChange()
    }

    /// Drops a recording that has not become a request yet. A request that is running goes on.
    func cancelRecording() {
        // A dropped recording ends the session only. The policy refuses to turn the mode off for it (and logs the refusal), and the mode
        // listens again.
        if mode.isOn { turnModeOff(.recordingCancelled) }
        guard recorder.isActive || live != nil else { return }
        if live != nil { endLive() }
        recorder.cancel()
        if !agent.isRunning { settle() }
        resolve(false)
        if mode.isOn { rearm() }
    }

    /// Stops listening or acting. Nothing more runs, and a question that waits is answered no.
    func stop(_ reason: String, by: DesktopTask.Stopper = .voice) {
        benchStoppedAt = Date().timeIntervalSince1970
        clearDrawing(reason)
        stopEpoch += 1
        voice.stop()
        closeFollowUp()
        if recorder.isActive { recorder.cancel() }
        if live != nil, !mode.listens { endLive() }
        // The flame stops where it is first, so the flight home that clearing an approval starts is not undone.
        flame.finished()
        agent.stop(reason: reason, by: by)
        resolve(false, ended: true)
        if !agent.isRunning { settle() }
    }

    /// The helper's x and the main agent's `desktop_helper_stop`. Stops what runs, turns desktop mode off, closes the microphones and hides
    /// the helper, also when its look is stuck. Returns whether anything was running or showing.
    @discardableResult
    func closeHelper(_ reason: DesktopModeOffReason) -> Bool {
        flameGone()
        screenFeed?.taskEnded()
        let wasActive = agent.isRunning || mode.isOn || recorder.isActive || live != nil || followUp != nil || avatar.isVisible
        if !agent.isRunning, !mode.isOn, live == nil, followUp == nil, avatar.isVisible {
            // Nothing ran, yet the helper shows: this is the stuck state. The line lets a later fix find its cause.
            let card = model.card.map { String(describing: $0.kind) } ?? "none"
            Self.log.notice("The helper was closed while idle: look \(model.look), presence \(model.presence), result \(String(describing: model.result)), micOpen \(model.micOpen), micLive \(model.micLive), card \(card).")
        }
        // First, so a refresh that the stop triggers cannot show the avatar again.
        dismissal.dismiss()
        sentenceTask?.cancel()
        if mode.isOn {
            turnModeOff(reason)
        } else {
            stop(reason.tag, by: reason == .mainAgent ? .mainAgent : .helperX)
            closeFollowUp(force: true)
            if live != nil { endLive() }
            idleTask?.cancel()
            escape = nil
            model.result = nil
            clearCard(.cleared)
            goIdle()
        }
        // A look that is stuck on something other than off would keep the avatar. It goes anyway: `leaveAvatar` hides it whatever the look
        // is, and does nothing when it is already leaving. A second `hide` would cancel the first one's completion.
        leaveAvatar()
        return wasActive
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
        // The speech model compiles on the first run after an install, which took minutes. Until it can transcribe, the detail says so.
        let loading = liveWarming && !liveReady
        model.title = loading ? Self.loadingSpeech : "Listening…"
        model.detail = loading ? "Ready in a moment. What you say now is read once it is ready." : (pendingNotice ?? "")
        pendingNotice = nil
        refresh()
    }

    private func recordingEnded() {
        if !inkShowing { escape = nil }
        if !agent.isRunning, showsRecording { settle() }
        onStateChange()
    }

    /// The avatar still shows "Listening…" or "Got it…", so nothing came of the recording and it goes.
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
    func run(_ transcript: String, timing: DesktopTiming = DesktopTiming(), replacing: Bool = false) {
        guard let task = begin(transcript, timing: timing, replacing: replacing) else {
            fail("The desktop agent is busy.")
            return
        }
        // A run that a later replace left behind ended when it was replaced: its late result shows nothing.
        let generation = agent.generation
        Task { [weak self] in
            let result = await task.value
            guard let self, !self.agent.wasReplaced(generation: generation) else { return }
            self.finished(result)
        }
    }

    /// New words replace the running task: it ends with "Replaced by your new request", and the new one starts at once, without waiting
    /// for the old request to unwind (part AO).
    private func replaceRequest(_ text: String) {
        started = Date()
        timing = DesktopTiming(started: started)
        run(text, timing: timing, replacing: true)
        _ = endRequest(DesktopRequestOutcome(reason: .stopped(by: .replaced(String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)))), check: .notRun, summary: ""))
        refresh()
    }

    /// The chat's `desktop_do` tool: runs a task like a spoken one and returns how it ended, or nil when a request or a recording is
    /// still going after 30 seconds. A live session that only waits for words is put aside: the follow-up listener keeps the microphone,
    /// so "stop" is heard. The avatar, the marker, the questions, pausing and stopping are the shortcut's.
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
        let ending = DesktopChatTurn.ending(of: result, modeListened: modeListened, replacedSession: turn == .runReplacingSession)
        finished(ending.result)
        return ending.result
    }

    private func begin(_ transcript: String, timing: DesktopTiming, gate: DesktopActionGate? = nil, replacing: Bool = false) -> Task<DesktopAgentResult, Never>? {
        let started = replacing ? agent.replace(with: transcript, timing: timing, gate: gate) : agent.start(transcript: transcript, timing: timing, gate: gate)
        guard let task = started else { return nil }
        helperRequestStarted()
        // The mic has a listener while this request runs, whatever started it (part AO).
        switch DesktopMicRoute.followUp(modeOn: mode.listens, micOpen: liveMic != nil, followUpOpen: followUp != nil, liveOpen: live != nil,
                                        start: gate == nil ? .other : .liveEarly) {
        case .keep: break
        case .open: speechEnded()
        case .replaceLive:
            live?.cancel()
            live = nil
            speechEnded()
        }
        // Every request this controller starts is the user's voice, except the chat's, which `runForChat` marks right after.
        agent.requestFromUser = true
        clearDrawing("next request")
        if followUp != nil { micWindow.runStarted() }
        stepPresence = nil
        idleTask?.cancel()
        model.result = nil
        playingDone = false
        if model.card?.kind != .approval { clearCard(.replaced) }
        escRelease?.cancel()
        if mode.isOn { armEscape() }
        // "continue" goes on with the request that stopped, so a later "try again" must not run the word "continue" as a request.
        if !(DesktopResume.isContinue(transcript) && agent.canContinue) { requestText = gate == nil ? transcript : (live?.transcript ?? transcript) }
        // An early request, started while the user may still talk, leaves the avatar listening: it moves on once the speech is final.
        if gate != nil, live?.isListening == true { return task }
        model.mode = .working
        model.title = "Working…"
        model.detail = gate == nil ? transcript : (live?.transcript ?? "")
        refresh()
        return task
    }

    private func fail(_ message: String) {
        flame.finished()
        model.mode = .failed
        model.title = message
        model.detail = ""
        model.result = .failed
        let hold = endRequest(.error(message))
        if !bubble.isShown { returnFlame(reason: nil) }
        refresh()
        settle(after: DesktopAvatarHold.seconds(.failed), cardHold: hold)
    }

    /// The one place a request ends in a notice: a card by the flame and, when allowed, the line said aloud. A waiting approval card is
    /// never replaced. Returns how long the card stays.
    @discardableResult
    private func endRequest(_ outcome: DesktopRequestOutcome?, startedByChat: Bool = false) -> TimeInterval {
        screenFeed?.taskEnded()
        guard let outcome else { return 0 }
        // A mode that went off shows no label: its notice is a card by the pet (S283).
        if case .modeOff = outcome.reason {
            clearStatus()
        } else if mode.listens, config().desktopControl.showStatusLabel, !modeOffHides {
            // With the mode on the label says "Listening" at once. The end text stays on the card and in the Helper log (part AL).
            statusStep = .listening
            offerStatus(DesktopStatusLabel.text(for: .listening) ?? "Listening", immediate: true)
        } else {
            statusState(.ended(outcome.reason, check: outcome.check))
        }
        guard let notice = DesktopEndNotice.notice(for: outcome) else { return 0 }
        let context = DesktopEndNotice.SpeakContext(
            speechOn: config().speech.canSpeak, quiet: quietReason() != nil, voiceModeActive: voiceModeActive(),
            chatReading: chatVoice.isPlaying(), startedByChat: startedByChat,
            speakReplies: config().desktopControl.speakReplies)
        let speaks = DesktopEndNotice.speaks(notice, context: context)
        let spokenSeconds = speaks ? DesktopEndNotice.estimatedSeconds(of: notice.spoken) : 0
        let hold = notice.hold(spokenSeconds: spokenSeconds)
        if model.card?.kind != .approval {
            switch notice.kind {
            case .failure:
                model.card = .failure(notice.text, offersSettings: DesktopCard.needsSettings(notice.text, missingKey: agent.missingKey))
            case .question: model.card = .question(notice.text)
            case .notice, .approval, .task: model.card = .notice(notice.text)
            }
            cardUntil = Date().addingTimeInterval(notice.kind == .question ? 0 : hold)
            bubbleShown(hold: notice.kind == .question ? nil : hold)
        }
        if speaks, let line = notice.spoken {
            Task { [weak self] in try? await self?.voice.say(line) }
        }
        return notice.kind == .question ? 0 : hold
    }

    /// The running task passed another dollar. A notice card by the pet, said under the same rules as every other notice. It never asks
    /// and never stops anything.
    private func costNotice(_ text: String) {
        guard model.card?.kind != .approval else { return }
        let notice = DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true)
        let context = DesktopEndNotice.SpeakContext(
            speechOn: config().speech.canSpeak, quiet: quietReason() != nil, voiceModeActive: voiceModeActive(),
            chatReading: chatVoice.isPlaying(), startedByChat: false,
            speakReplies: config().desktopControl.speakReplies)
        let speaks = DesktopEndNotice.speaks(notice, context: context)
        let hold = DesktopEndNotice.holdSeconds(kind: .notice, text: text, spokenSeconds: speaks ? DesktopEndNotice.estimatedSeconds(of: text) : 0)
        model.card = .notice(text)
        cardUntil = Date().addingTimeInterval(hold)
        bubbleShown(hold: hold)
        refresh()
        if speaks { Task { [weak self] in try? await self?.voice.say(text) } }
    }

    /// The reply to a request the helper handed over, when the chat window is closed and nothing is read aloud: a notice card by the
    /// flame with the first sentences, and the line that says where the rest is. It waits behind an approval, like every notice.
    func showHandoverReply(_ text: String) {
        guard model.card?.kind != .approval else { return }
        let hold = DesktopEndNotice.holdSeconds(kind: .notice, text: text, spokenSeconds: 0)
        model.card = .notice(text)
        cardUntil = Date().addingTimeInterval(hold)
        bubbleShown(hold: hold)
        Self.log.notice("Handover reply shown as a card, \(text.count) characters")
        refresh()
    }

    // MARK: The agent's state

    private func working(_ status: String) {
        // Until the speech is final the avatar listens, then it only moves forward.
        if live?.isListening == true { return }
        guard model.mode == .working || model.mode == .paused else { return }
        model.title = status
        refresh()
    }

    private func agentState(_ state: DesktopAgent.State) {
        if state == .idle { removeMonitor() } else { installMonitor() }
        model.thinking = agent.showsThinking
        switch state {
        case .paused: model.mode = .paused
        case .confirming: model.mode = .asking
        case .thinking, .acting: if model.mode == .paused || model.mode == .asking { model.mode = .working }
        case .idle: break
        }
        refresh()
        onStateChange()
    }

    func finished(_ result: DesktopAgentResult) {
        // The mode listens again after every request that leaves no open microphone: nothing heard, an early command, a request that
        // ran while a call had closed the microphone. `rearm` checks that nothing listens already.
        defer {
            // While the mode only listens, Esc is not held. Inside the window of a first Esc, its release task lets go.
            if mode.isOn, !agent.isRunning, !mode.escPending(at: Date()), !inkShowing { escape = nil }
            rearm()
        }
        stepPresence = nil
        if mode.listens { listenTiming.ended(at: Date()) }
        flame.finished()
        drawingFinishedAt = Date()
        removeMonitor()
        if followUp != nil, !agent.isRunning { micWindow.runEnded(at: Date()) }
        // A sentence the model never read becomes the next request.
        if let leftover = agent.takeLeftover() { startFollowUpRequest(leftover) }
        let ended: DesktopAvatarLook.Result
        switch result.kind {
        case .done:
            model.mode = .finished
            ended = result.handedOver ? .handedOver : .done
            playingDone = ended == .done
        case .ignored:
            // Nothing came of it, so the microphone does not stay open with no avatar to show its sign.
            closeFollowUp()
            returnFlame(reason: nil)
            settle()
            return
        case .failed:
            model.mode = .failed
            ended = .failed
        case .stopped, .declined:
            // Saying no and stopping both end in the Stopped look.
            model.mode = .finished
            ended = .stopped
        }
        // An early end has a short line for the title and the full account below it.
        model.title = result.headline ?? result.summary
        model.detail = result.headline == nil ? "" : result.summary
        model.canResume = result.resumable && result.kind == .failed
        // Part BB: only an answer, his input or a failure shows a message. Every other end shows nothing and listens at once, with no
        // Done or Stopped look to hold.
        let outcome = DesktopRequestOutcome(result: result, targetName: (agent.handoverAgentName ?? agent.mainAgentName)())
        var silent = false
        if case .modeOff? = result.stopper {} else if let outcome { silent = DesktopEndPresentation.decide(outcome).isNone }
        model.result = silent ? nil : ended
        if silent { playingDone = false }
        // `turnModeOff` already showed and said the mode-off notice, which names the task it stopped. A second one would repeat it.
        var hold: TimeInterval = 0
        if case .modeOff? = result.stopper {
            screenFeed?.taskEnded()
        } else {
            hold = endRequest(outcome, startedByChat: result.startedByChat)
        }
        if let outcome, let line = DesktopEndPresentation.reasonLine(for: outcome.reason) { Self.log.notice("\(line)") }
        if silent, let outcome {
            // Nothing to show: the ended task's card goes and the flame flies home now (S627, S630).
            clearCard(.ended, because: DesktopEndPresentation.returnWord(for: outcome.reason))
        }
        // With no bubble to wait for, the flame flies back at once. With one, it waits there until the bubble ends (S414).
        if !silent, !bubble.isShown { returnFlame(reason: nil) }
        refresh()
        settle(after: silent ? 0 : DesktopAvatarHold.seconds(ended), cardHold: hold)
    }

    func refresh() {
        syncHome()
        updatePresence()
        syncMic()
        let companion = config().desktopControl.companion
        model.companion = companion
        let pet = petFrame()
        lastPetFrame = pet
        let rest = restCenter()
        flame.petMoved(rest: rest)
        flame.displaysChanged(Self.screenFrames(), rest: rest)
        if !avatarLeaving {
            if avatarMayShow {
                if flame.state == .hidden { flame.show(rest: rest) }
                avatar.show(near: petFrame(), popped: false)
            } else {
                leaveAvatar()
            }
        }
        applyFlame(animated: false)
        let spot = avatar.spot(near: pet)
        cardPanel.labelFrame = marker.statusScreenFrame
        chipPanel.labelFrame = marker.statusScreenFrame
        if let card = model.card, !avatarLeaving {
            cardPanel.present(card, near: Self.cgRect(spot.frame), side: spot.side, pet: pet, avoid: targetFrame)
        }
        placeChip()
        drawStatus()
    }

    /// The running task changed or ended. The chip shows while a task runs and goes with it.
    private func taskChanged(_ task: DesktopTask?) {
        chipTask = task
        chipTimer?.cancel()
        chipTimer = nil
        guard task != nil else { chipPanel.hide(); return }
        placeChip()
    }

    /// The minute redraw changes only the time text, so it runs only while the time shows (S303). Switching the setting on starts it at the
    /// chip's next redraw; switching it off ends it at its next tick.
    private func syncChipTimer() {
        guard showsTaskTime, chipTask?.isRunning == true else { chipTimer?.cancel(); chipTimer = nil; return }
        guard chipTimer == nil else { return }
        chipTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                if !self.showsTaskTime { self.chipTimer = nil; self.placeChip(); return }
                self.placeChip()
            }
        }
    }

    private var showsTaskTime: Bool { config().desktopControl.showTaskTime }

    /// One line in the Helper log, for a change that is not part of a task ("Interrupt words changed: ...").
    func writeHelperLog(_ line: String) { agent.writeLog(line) }

    /// Shows the chip by the helper, away from the card above it and from the pointer's target. Nothing shows while the helper is leaving.
    private func placeChip() {
        guard let task = chipTask, task.isRunning, !avatarLeaving, avatar.isVisible else { chipPanel.hide(); return }
        syncChipTimer()
        let pet = petFrame()
        let spot = avatar.spot(near: pet)
        let above = cardPanel.isVisible ? cardPanel.panel.frame : targetFrame
        chipPanel.present(DesktopTaskChip.make(task: task, now: Date(), showTime: showsTaskTime).card, near: Self.cgRect(spot.frame), side: spot.side, pet: pet, avoid: above)
    }

    /// The chip's x: the task ends as stopped by the x, and desktop mode stays on.
    private func taskChipClosed() {
        Self.log.notice("Task chip closed: stopping the task.")
        chipPanel.hide()
        stop("the task chip", by: .taskX)
    }

    private static func cgRect(_ r: DesktopRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }

    /// The pet moved (a drag): the helper and its card follow. It never shows or hides anything and does nothing while the pet stands still.
    func followPet(_ frame: CGRect) {
        guard frame != lastPetFrame, avatar.isVisible || cardPanel.isVisible || chipPanel.isVisible else { return }
        lastPetFrame = frame
        // A flame resting by the pet follows it; one that stayed at an action does not (S347).
        flame.petMoved(rest: restCenter(petFrame: frame))
        applyFlame(animated: false)
        let spot = avatar.spot(near: frame)
        if cardPanel.isVisible { cardPanel.move(nearHelper: Self.cgRect(spot.frame), side: spot.side, pet: frame) }
        if chipPanel.isVisible { chipPanel.move(nearHelper: Self.cgRect(spot.frame), side: spot.side, pet: frame) }
    }

    private func noteTarget(_ highlight: DesktopHighlight?) {
        guard case .outline(let rect)? = highlight?.shape else { targetFrame = nil; return }
        let height = NSScreen.screens.first?.frame.height ?? 0
        targetFrame = CGRect(x: rect.x, y: height - rect.y - rect.height, width: rect.width, height: rect.height)
    }

    /// What the agent is doing for the pet and the avatar. Called whenever the state changes.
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
                                              step: stepPresence, micOpen: model.micOpen, playingDone: playingDone)
        model.canRetry = presence == .failed && !requestText.isEmpty
        // "try again" is a command only while the Failed look shows.
        agent.retryActive = model.canRetry
        guard presence != model.presence else { return }
        model.presence = presence
        onPresence(presence)
    }

    /// The x on a card hid it. Only the model's card goes: a waiting approval is still answered by a spoken yes or no or declined by its
    /// timeout, a question card's follow-up microphone stays open, a failure keeps its look until its timer, and the request runs on.
    func cardClosed() {
        let kind = model.card.map { String(describing: $0.kind) } ?? "none"
        Self.log.notice("Card closed: \(kind).")
        model.card = nil
        endBubble(.closed)
    }

    /// Fades the card out in 0.2 s. Whatever takes the card away reports to the end bubble, which tells the flame (S413).
    func clearCard(_ reason: DesktopEndBubble.Reason = .cleared, because word: String? = nil) {
        if reason == .ended {
            // The task ended with no message: whatever card it left goes, and the flame flies home at once, bubble or not (part BB).
            _ = bubble.end(.ended)
            returnFlame(reason: .ended, because: word)
        } else {
            endBubble(reason)
        }
        guard model.card != nil || cardPanel.isVisible else { return }
        model.card = nil
        cardPanel.fadeOut()
    }

    /// The avatar hops back into the pet, and everything it showed is reset once it has gone.
    private func leaveAvatar(_ caller: String = #function) {
        guard avatar.isVisible, !avatarLeaving else { return }
        if mode.isOn {
            Self.log.notice("Helper idle while desktop mode is on: \(caller), look \(model.look), mic \(liveMic != nil ? "open" : "closed")")
        }
        avatarLeaving = true
        chipPanel.hide()
        avatar.hide(animated: true) { [weak self] in
            guard let self else { return }
            self.avatarLeaving = false
            self.flame.hide()
            self.marker.setFlame(at: nil)
            self.presentHeldCard()
            // Desktop mode came back on while the avatar was leaving: it stays.
            if self.avatarMayShow { self.refresh() } else { self.goIdle() }
        }
    }

    /// A card still in its hold stays by the pet with no avatar, and clears when the hold ends.
    private func presentHeldCard() {
        guard cardHolding, let card = model.card else { return }
        let pet = petFrame()
        let spot = avatar.spot(near: pet)
        cardPanel.present(card, near: Self.cgRect(spot.frame), side: spot.side, pet: pet, avoid: nil)
        cardClearTask?.cancel()
        let wait = max(0.1, cardUntil.timeIntervalSinceNow)
        cardClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            if !Task.isCancelled { self?.clearCard(.timedOut) }
        }
    }

    /// The mode went off: the label and the flame go at once, and a label text that is still waiting its 0.6 s is dropped (S283, S284).
    private func hideHelperForModeOff() {
        modeOffHides = true
        clearStatus()
        marker.hide()
    }

    /// The end of a request's look: the avatar goes back to listening while the mode or an open microphone listens, else into the pet.
    /// A failure holds as long as its card, and a question holds until it is answered or the mic window closes.
    private func settle(after seconds: TimeInterval = 0, cardHold: TimeInterval = 0) {
        idleTask?.cancel()
        // The card stays for its own hold even when the look returns to listening earlier.
        cardClearTask?.cancel()
        if cardHold > seconds {
            cardClearTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(cardHold * 1_000_000_000))
                if !Task.isCancelled { self?.endNote() }
            }
        }
        guard seconds > 0 else { return endNote() }
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.endNote() }
        }
    }

    /// A failure or notice card whose hold has not passed. It stays through the look's return to listening and the avatar's leaving.
    private var cardHolding: Bool {
        (model.card?.kind == .failure || model.card?.kind == .notice) && Date() < cardUntil
    }

    private func endNote() {
        model.result = nil
        playingDone = false
        if !cardHolding, model.card?.kind == .failure || model.card?.kind == .notice || (!mode.isOn && followUp == nil) { clearCard(.timedOut) }
        if mode.isOn || followUp != nil { showListening() } else { goIdle() }
    }

    private func goIdle(_ caller: String = #function) {
        if mode.isOn {
            Self.log.notice("Helper idle while desktop mode is on: \(caller), look \(model.look), mic \(liveMic != nil ? "open" : "closed")")
        }
        clearStatus()
        model.mode = .listening
        model.canRetry = false
        model.canResume = false
        model.result = nil
        playingDone = false
        agent.retryActive = false
        targetFrame = nil
        stepPresence = nil
        model.presence = .idle
        model.thinking = false
        model.level = 0
        if model.card?.kind != .approval, !cardHolding { clearCard(.timedOut) }
        leaveAvatar()
        onPresence(.idle)
    }

    // MARK: Drawing

    private var drawLife: DesktopDrawLife?
    private var drawWatch: Task<Void, Never>?
    /// When the request that drew ended, so the hold starts after its answer is spoken.
    private var drawingFinishedAt: Date?

    /// The card's area in screen points, which a drawing keeps out of.
    /// The side of the pointer the flame sits on, kept so a small move does not flip it.
    private var flameSide: DesktopHelperSide?
    /// Where the one flame is (S338). The avatar panel draws it.
    private(set) var flame = DesktopFlamePosition()

    // MARK: The label under the flame

    private var statusThrottle = DesktopStatusThrottle()
    private var statusDueTask: Task<Void, Never>?
    /// The last step state an event reported, and the text last offered for it or for a look.
    private var statusStep: DesktopStatusState?
    private var statusModelText: String?

    /// The state of the helper as a few words under the flame. Each text stays at least 0.6 s and the latest wins; an end shows at once.
    /// It costs no model call and no screenshot, and the setting hides every text, the action texts included.
    private func statusState(_ state: DesktopStatusState) {
        guard config().desktopControl.showStatusLabel else { return clearStatus() }
        guard !modeOffHides else { return }
        statusStep = state
        guard let text = DesktopStatusLabel.text(for: state) else { return }
        var immediate = false
        if case .ended = state { immediate = true }
        offerStatus(text, immediate: immediate)
    }

    /// The label for the state that draws the ring (`DesktopStatusModel`), drawn in the same pass as the ring. The events above keep
    /// the action texts and the end words; the model covers every look, so a ring on screen never has no label, whatever order the
    /// events came in (S290, S291).
    private func drawStatus() {
        let setting = config().desktopControl.showStatusLabel
        guard setting, !modeOffHides else { return clearStatus() }
        guard let text = DesktopStatusModel.make(look: model.look, step: statusStep, modeOn: mode.isOn, setting: setting),
              text != statusModelText else { return }
        offerStatus(text, immediate: false)
    }

    private func offerStatus(_ text: String, immediate: Bool) {
        statusModelText = text
        if let shown = statusThrottle.offer(text, at: Date(), immediate: immediate) {
            statusDueTask?.cancel()
            marker.setStatus(shown)
        } else if let due = statusThrottle.nextDue {
            statusDueTask?.cancel()
            statusDueTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, due.timeIntervalSinceNow) * 1_000_000_000) + 20_000_000)
                guard !Task.isCancelled, let self, !self.modeOffHides else { return }
                if let next = self.statusThrottle.due(at: Date()) { self.marker.setStatus(next) }
            }
        }
    }

    private func clearStatus() {
        statusModelText = nil
        statusStep = nil
        statusDueTask?.cancel()
        statusThrottle.clear()
        marker.setStatus(nil)
    }

    /// The marker drew `text`, or took the label down (nil).
    private func statusDrawn(_ text: String?) {
        if let text { statusThrottle.markDrawn(text, at: Date()) } else { statusThrottle.markHidden() }
        keepCardsClearOfLabel()
    }

    /// The cards and the task chip make room for the label under the flame; the label never moves for them (S310).
    private func keepCardsClearOfLabel() {
        let frame = marker.statusScreenFrame
        guard frame != cardPanel.labelFrame || frame != chipPanel.labelFrame else { return }
        cardPanel.labelFrame = frame
        chipPanel.labelFrame = frame
        repositionAroundFlame()
    }

    /// The card and the chip stand beside the flame wherever it is (S340).
    private func repositionAroundFlame() {
        guard !avatarLeaving else { return }
        let pet = petFrame()
        let spot = avatar.spot(near: pet)
        if cardPanel.isVisible { cardPanel.move(nearHelper: Self.cgRect(spot.frame), side: spot.side, pet: pet) }
        placeChip()
    }

    /// The service is about to move the real pointer to `point` (global top-left points). The flame flies beside it.
    func pointerMoved(_ point: DesktopPoint) {
        let displays = Self.displayBounds()
        let anchor = DesktopPointerCompanion.anchor(pointer: point, displays: displays, current: flameSide)
        flameSide = anchor.side
        flameFlies(toTopLeft: anchor.point)
    }

    /// The one flame flies to a point in global top-left points (the avatar panel moves, 0.2 s). It rests on the corner of the target.
    private func flameFlies(toTopLeft point: DesktopPoint) {
        let height = NSScreen.screens.first?.frame.height ?? 0
        let target = DesktopPoint(x: point.x + 14, y: height - point.y + 14)
        let frames = Self.screenFrames()
        let display = frames.first { $0.contains(target) } ?? frames.first
        flame.fly(to: display.map { DesktopFlamePosition.clamp(target, in: $0) } ?? target)
        applyFlame(animated: true)
        repositionAroundFlame()
        DispatchQueue.main.asyncAfter(deadline: .now() + DesktopAvatarPanel.flyDuration) { [weak self] in self?.flame.arrived() }
    }

    /// The mode went off or the helper was closed: the flame is gone.
    private func flameGone() {
        flameSide = nil
        flame.hide()
        applyFlame(animated: false)
    }

    /// A card shows as the end bubble. One that was still up ends as replaced and the flame stays where it is.
    private func bubbleShown(hold: TimeInterval?) {
        bubble.shown(hold: hold, at: Date())
    }

    /// The end bubble ends once, with one reason, and the flame hears it.
    private func endBubble(_ reason: DesktopEndBubble.Reason) {
        guard let ended = bubble.end(reason) else { return }
        returnFlame(reason: ended)
    }

    /// The flame that stayed flies back beside the pet: the bubble ended, or the task ended with no bubble (`reason` nil). A new request
    /// cancels it: the bubble ends as replaced, and the new task flies from where the flame is.
    private func returnFlame(reason: DesktopEndBubble.Reason?, because word: String? = nil) {
        let rest = restCenter()
        let flew: Bool
        if let reason {
            flew = flame.bubbleEnded(reason: reason, rest: rest, taskRunning: agent.isRunning)
            if reason == .cleared { applyFlame(animated: false) }
        } else {
            flew = flame.finishedWithoutBubble(rest: rest)
        }
        guard flew else { return }
        Self.log.notice("\(DesktopEndBubble.returnedLine(reason, savedSpot: flame.home != nil, because: word))")
        applyFlame(animated: true)
        repositionAroundFlame()
        DispatchQueue.main.asyncAfter(deadline: .now() + DesktopAvatarPanel.flyDuration) { [weak self] in
            guard let self else { return }
            self.flame.arrived()
            self.applyFlame(animated: false)
        }
    }

    /// The displays as the flame's saved spot sees them: UUID, visible frame, main or not.
    private static func flameDisplays() -> [DesktopFlameHome.Display] {
        NSScreen.screens.enumerated().compactMap { index, screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue(),
                  let id = CFUUIDCreateString(nil, uuid) as String? else { return nil }
            let v = screen.visibleFrame
            return DesktopFlameHome.Display(id: id, visible: DesktopRect(x: v.minX, y: v.minY, width: v.width, height: v.height), isMain: index == 0)
        }
    }

    /// Reads the saved resting spot from the config and resolves it against the displays now (S431). A spot that changed or was reset in
    /// Settings moves the flame there or sends it back beside the pet (S429).
    func syncHome() {
        let target = config().desktopControl.flameHome.flatMap { $0.resolve(displays: Self.flameDisplays()) }
        guard target != flame.home else { return }
        avatar.homeCenter = target.map { CGPoint(x: $0.x, y: $0.y) }
        guard let target else {
            flame.setHome(nil)
            let flew = flame.resetHome(rest: restCenter())
            Self.log.notice("\(DesktopFlameHome.resetLine)")
            applyFlame(animated: flew)
            repositionAroundFlame()
            if flew { scheduleArrival() }
            return
        }
        if case .rest = flame.state { flame.moveHome(to: target) } else { flame.setHome(target) }
        applyFlame(animated: false)
        repositionAroundFlame()
    }

    private func scheduleArrival() {
        DispatchQueue.main.asyncAfter(deadline: .now() + DesktopAvatarPanel.flyDuration) { [weak self] in
            guard let self else { return }
            self.flame.arrived()
            self.applyFlame(animated: false)
        }
    }

    /// He dropped the flame (S427, S428): the spot is saved, the flame rests there, and an end bubble that was showing ends as closed.
    private func flameDropped(_ center: CGPoint) {
        guard flame.canDrag(taskRunning: agent.isRunning) else { return }
        let displays = Self.flameDisplays()
        guard let home = DesktopFlameHome.make(point: DesktopPoint(x: center.x, y: center.y), displays: displays),
              let point = home.resolve(displays: displays) else { return }
        saveFlameHome(home)
        avatar.homeCenter = CGPoint(x: point.x, y: point.y)
        flame.moveHome(to: point)
        let number = (displays.firstIndex { $0.id == home.displayID } ?? 0) + 1
        Self.log.notice("\(DesktopFlameHome.movedLine(display: number, point: point))")
        if model.card != nil { cardClosed() } else { endBubble(.closed) }
        applyFlame(animated: false)
        repositionAroundFlame()
    }

    /// Where the flame rests beside the pet, in AppKit screen coordinates.
    private func restCenter(petFrame frame: CGRect? = nil) -> DesktopPoint {
        let point = DesktopAvatarPanel.restingPoint(of: avatar.restSpot(near: frame ?? petFrame()))
        return DesktopPoint(x: point.x, y: point.y)
    }

    /// Puts the avatar panel, which is the one flame, and the label's anchor where the flame state says.
    private func applyFlame(animated: Bool) {
        let point = flame.point.map { CGPoint(x: $0.x, y: $0.y) }
        if avatar.isVisible { avatar.moveFlame(to: flame.isAway ? point : nil, near: petFrame(), animated: animated && flame.isAway) }
        marker.setFlame(at: point)
    }

    /// The displays' frames in AppKit screen coordinates.
    private static func screenFrames() -> [DesktopRect] {
        NSScreen.screens.map { DesktopRect(x: $0.frame.minX, y: $0.frame.minY, width: $0.frame.width, height: $0.frame.height) }
    }

    private static func displayBounds() -> [DesktopRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map {
            let rect = CGDisplayBounds($0)
            return DesktopRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
        }
    }

    func cardArea() -> [DesktopRect] {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return [cardPanel, chipPanel].filter(\.isVisible).map {
            let frame = $0.panel.frame
            return DesktopRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
        }
    }

    /// True while marks show (or are about to be cleared by their life rules). Esc is held for as long as this is true.
    private var inkShowing: Bool { ink.isShowing }
    private var scrollMonitor: Any?

    /// The `draw` tool ran: show the shapes and the message (or clear), and watch the window they are on. It never touches the microphone,
    /// the input guard or the request, so listening goes on. A new call replaces the marks at once, without the fade.
    private func drawing(_ shapes: [DesktopDrawShape]?, message: String?, window: DesktopRect?, app: String) {
        guard let shapes else { return clearDrawing("draw clear") }
        ink.show(shapes: shapes, message: message, frontWindow: window)
        drawLife = DesktopDrawLife(window: window, app: app)
        drawingFinishedAt = nil
        Self.log.notice("drawing shown: \(shapes.count) shapes\(message == nil ? "" : " and a message")")
        // Esc clears the ink, so it is held while the ink shows, also when no task runs.
        armEscape()
        installScrollMonitor()
        drawWatch?.cancel()
        drawWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.watchDrawing()
            }
        }
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            // A scroll the agent posts itself carries a marker and is not the user's.
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DesktopInputGuard.ownEventMarker { return }
            MainActor.assumeIsolated { self?.userScrolled() } // the handler runs on the main thread
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
    }

    private func userScrolled() {
        guard var life = drawLife else { return }
        life.scrolled()
        drawLife = life
        clearDrawing(DesktopDrawLife.Reason.scrolled.rawValue)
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

    /// The x on the big message hid it. With marks left the shapes keep their life rules and Esc still clears them. With none, the drawing
    /// ends as if cleared.
    private func messageClosed(_ marksLeft: Bool) {
        Self.log.notice("Drawing message closed, marks left: \(marksLeft).")
        if !marksLeft { clearDrawing("message closed") }
    }

    /// Fades the ink out over 0.8 s and lets go of Esc and the scroll monitor when nothing else needs them.
    private func clearDrawing(_ reason: String) {
        drawWatch?.cancel()
        drawWatch = nil
        drawingFinishedAt = nil
        removeScrollMonitor()
        guard drawLife != nil || ink.isShowing else { return }
        drawLife = nil
        ink.clear()
        Self.log.notice("drawing cleared: \(reason)")
        releaseEscapeAfterInk()
    }

    /// Esc was armed for the ink. Let it go unless a task, a question, the first Esc of a double Esc or an open microphone needs it.
    private func releaseEscapeAfterInk() {
        guard !agent.isRunning, pending == nil, !mode.escPending(at: Date()) else { return }
        if mode.isOn { escape = nil } else if liveMic == nil, !showsRecording { escape = nil }
    }

    // MARK: Questions

    private var askedAt = Date()
    /// When the card of the last end may go.
    private var cardUntil = Date.distantPast
    /// The end card's life, the one owner of when the flame flies back beside the pet (part AQ).
    private var bubble = DesktopEndBubble()
    private var cardClearTask: Task<Void, Never>?

    /// Asks on the card and listens for a spoken answer. A click on Yes, or a spoken yes, continues. Anything else cancels.
    private func ask(_ question: String) async -> Bool {
        resolve(false)
        askedAt = Date()
        // A clip of the chat's answer that plays now waits until the question is answered. Pieces behind it wait through `holdsChatVoice`.
        sharing.questionAsked()
        return await withCheckedContinuation { continuation in
            pending = continuation
            model.mode = .asking
            model.title = question
            model.detail = "Say yes, or click Yes."
            model.card = .approval(question)
            // The question is said aloud too, unless the user cannot hear it now.
            let context = DesktopEndNotice.SpeakContext(
                speechOn: config().speech.canSpeak, quiet: quietReason() != nil, voiceModeActive: voiceModeActive(),
                chatReading: chatVoice.isPlaying(), startedByChat: false,
            speakReplies: config().desktopControl.speakReplies)
            if DesktopEndNotice.speaks(DesktopEndNotice(text: question, spoken: question, kind: .approval, closable: true), context: context) {
                Task { [weak self] in try? await self?.voice.say(question) }
            }
            refresh()
            // With the microphone open, the spoken yes or no arrives as a sentence.
            if followUp == nil { answer.start() }
            pendingTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.answerTimeout * 1_000_000_000))
                if !Task.isCancelled { self?.resolve(false) }
            }
        }
    }

    private func resolve(_ yes: Bool, ended: Bool = false) {
        guard let continuation = pending else { return }
        pending = nil
        sharing.questionResolved()
        pendingTimeout?.cancel()
        pendingTimeout = nil
        answer.cancel()
        model.mode = .working
        // A stop clears the approval as the task's end, so the flame goes home. Any other answer keeps the flame for the next step.
        if model.card?.kind == .approval { ended ? clearCard(.ended, because: "stop") : clearCard(.replaced) }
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

/// The helper's own voice for the barge-in.
@MainActor
private final class VoiceBargePlayer: DesktopBargePlayer {
    private let voice: SpeechPlayer
    init(voice: SpeechPlayer) { self.voice = voice }
    var isPlaying: Bool { voice.isPlayingAudio }
    func pause() { voice.pause() }
    func resume() { voice.resume() }
    func stop() { voice.stop() }
}

/// The chat's read-aloud for the barge-in. The stop goes through `ChatVoiceSharing.userWordsHeard`, the chat's owner call.
@MainActor
private final class ChatBargeAdapter: DesktopBargeChat {
    private unowned let sharing: ChatVoiceSharing
    init(sharing: ChatVoiceSharing) { self.sharing = sharing }
    var isPlaying: Bool { sharing.link.isPlaying() }
    func pause() { sharing.voiceCutPaused() }
    func resume() { sharing.voiceCutResumed() }
    func userWordsHeard() { sharing.userWordsHeard(isEcho: false) }
}

// MARK: The bench's test-mode entries (part BC)

extension DesktopAgentController {
    /// A finished sentence, handed to the same path as one from the open microphone.
    func benchHear(_ text: String) {
        armEscape()
        sentence(text, heardAt: Date())
    }

    /// The samples of a WAV, fed to a live speech session in place of the microphone, in 100 ms chunks followed by 1.5 s of silence so the
    /// end of the sentence is found. No microphone is opened and no Microphone grant is needed.
    @discardableResult
    func benchHearSamples(_ samples: [Float]) -> Double {
        armEscape()
        if live == nil {
            let session = makeLiveSession()
            micStart = DesktopMicStart()
            session.start()
        }
        // Real time, as a microphone delivers it: 0.1 s every 0.1 s, then 3 s of silence so the end of the sentence is found.
        let chunk = 1_600
        let padded = samples + [Float](repeating: 0, count: 48_000)
        let begun = Date().timeIntervalSince1970
        Task { [weak self] in
            var at = 0
            while at < padded.count {
                guard let session = self?.live else { return }
                session.feed(Array(padded[at..<min(at + chunk, padded.count)]))
                at += chunk
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return begun + BenchWav.speechEnd(samples)
    }

    func benchAnswer(_ yes: Bool) { resolve(yes) }

    /// What the bench reads between steps: where the flame is, whether the helper listens, the card, the task and the effort.
    func benchState() -> [String: Any] {
        let flameState: String
        switch flame.state {
        case .hidden: flameState = "hidden"
        case .rest: flameState = "rest"
        case .flying: flameState = "flying"
        case .at: flameState = "at"
        case .stayed: flameState = "stayed"
        }
        return [
            "modeOn": model.modeOn,
            "running": agent.isRunning,
            "listening": model.mode == .listening,
            "flame": flameState,
            "flameAtHome": flameState == "rest",
            "escArmed": escape != nil,
            "heardAt": benchHeardAt,
            "stoppedAt": benchStoppedAt,
            "card": model.card.map { String(describing: $0.kind) } ?? "none",
            "chip": agent.currentTask != nil,
            "effort": agent.currentEffort.rawValue,
            "cardText": model.card?.text ?? "",
        ]
    }
}
