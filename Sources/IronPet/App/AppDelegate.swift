import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import IronPetKit
import SwiftUI
import Carbon
import Combine
import OSLog
import IronPetMacServer

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// The one set of platform adapters, built here and handed to everything that spawns a process or reads a secret.
    lazy var platform = Platform.mac(meetings: meeting, speech: chat.speech,
                                             presence: MacPresenceSource(ignoredMicApps: { ConfigStore.shared.config.meetings.ignoredMicApps }))
    /// The presence source the away checks read. Test mode moves its idle time with `/test/idle`; the automation clock keeps the real one.
    private lazy var awayPresence = MacPresenceSource(ignoredMicApps: { ConfigStore.shared.config.meetings.ignoredMicApps })
    /// Every client connected to the core: this app as the local client, and each paired phone with its event socket open.
    private let clients = ClientRegistry()
    /// The saved API keys: ids and titles in the config, values in the secret store. Memory in `--test-mode`, like the other key stores.
    lazy var apiKeys = APIKeys(secrets: TelegramAPI.testMode ? InMemorySecretStore() : platform.secrets, config: ConfigStore.shared)
    private lazy var voiceKey = VoiceKey(store: platform.secrets, keys: apiKeys)
    /// The Composio sign-in. Memory in `--test-mode`, where a Keychain approval dialog would block an automated run.
    lazy var composio = ComposioAPI(
        store: ComposioCredentialStore(store: TelegramAPI.testMode ? InMemorySecretStore() : platform.secrets, keys: apiKeys),
        transport: { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }, known: TelegramAPI.testMode ? ComposioKnownApps() : ComposioKnownApps.standard())
    /// The apps connected straight to their own MCP servers, and custom servers. Memory in `--test-mode`, like the Composio sign-in.
    lazy var connections = ConnectionsAPI(store: TelegramAPI.testMode ? ConnectionStore() : .standard(),
                                          secrets: ConnectionSecrets(store: TelegramAPI.testMode ? InMemorySecretStore() : platform.secrets), composio: composio)
    /// Pressing Connect on an app, from Settings, the first-run Apps step and a `ironpet://connect/<slug>` link.
    lazy var connectFlow = ConnectFlow(composio: composio, connections: connections, browser: { BrowserSignIn.browser() }, open: { NSWorkspace.shared.open($0) })
    private lazy var appsService = AppsService(connections: connections, composio: composio, approver: api.appsApprover())
    /// Which Mac apps the user connected for agents. Memory in `--test-mode`, like the connections.
    private lazy var deviceAppsState = TelegramAPI.testMode ? DeviceAppsStore() : .standard()
    /// The Mac's Calendar and Reminders for agents. The tools exist only while the user has connected the app.
    private lazy var deviceCalendarStore = EventKitCalendar()
    private lazy var deviceCalendarTools = DeviceCalendarTools(store: deviceCalendarStore, state: deviceAppsState, approver: api.appsApprover())
    /// The bot token's store. Memory in `--test-mode`, where a Keychain approval dialog would block an automated run.
    private lazy var telegramTokens: TelegramTokenStore = TelegramAPI.testMode ? MemoryTokenStore() : TelegramToken(secrets: platform.secrets, keys: apiKeys)
    let store = SessionStore()
    let signals = SignalStore()
    /// Permission requests from background jobs and automation sessions.
    private lazy var backgroundPermissions = BackgroundPermissions(signals: signals, timeout: {
        TimeInterval(ConfigStore.shared.config.jobs.permissionTimeoutMinutes * 60)
    })
    let chat = ChatSession(loadsThreads: false, speech: SpeechPlayer())
    private lazy var recordingKeys = RecordingKeys(voice: chatModel.voice, heldModifiers: {
        Shortcut(ConfigStore.shared.config.hotkeys.voice)?.modifiers ?? 0
    })
    /// Dictation into other apps. It records with its own `VoiceController`, so the chat's voice note is untouched.
    private lazy var dictation: DictationController = {
        let controller = DictationController(delivery: DictationDelivery(focus: AXFocusReader(), board: .general, sendPaste: PasteKeystroke.send))
        controller.voice.voiceKey = voiceKey
        controller.canStart = { [weak self] in !(self?.chatModel.voice.isBusy ?? false) }
        controller.onNotice = { [weak self] title, body in
            self?.announcer.automation(AutomationNotice(id: "dictation", symbol: "mic.fill", tint: .warn, title: title, body: body, expires: 8))
        }
        return controller
    }()
    /// The reply hotkey: reads the window in front on demand and writes the reply into the focused field.
    private lazy var replyDraft: ReplyDraftController = {
        var dependencies = ReplyDraftController.Dependencies()
        dependencies.context = { [weak self] in self?.replyDraftContext(for: $0) ?? "" }
        dependencies.identity = { [weak self] in self?.api?.memory?.userIdentity() ?? UserIdentity() }
        dependencies.voice = { [weak self] kind, app, title, url, conversation in self?.replyDraftVoice(kind, app, title, url, conversation) ?? "" }
        dependencies.tone = { [weak self] kind in (try? self?.api?.prompts.get(kind.promptId))?.text ?? "" }
        dependencies.draft = { [weak self] prompt in
            guard let self else { return .failure(ReflectionError("ironpet is closing")) }
            return await self.draftReply(prompt)
        }
        dependencies.deliver = { text, target in
            await DictationDelivery(focus: AXFocusReader(), board: .general, sendPaste: PasteKeystroke.send).deliver(text, replacing: target)
        }
        dependencies.recordDraft = { [weak self] draft in
            guard let self, self.config.config.screenCapture.enabled, let store = self.capture?.store else { return }
            // The agent took a while: capture may have been paused, the screen locked or the app excluded since the checks ran.
            let privacy = self.replyDraftPrivacy()
            guard privacy.checkApp(draft.app) == nil, !privacy.isPrivateWindow(app: draft.app, title: draft.title) else { return }
            // A database write waits for capture's writes, so it stays off the main thread.
            Task.detached(priority: .utility) { store.recordReplyDraft(draft) }
        }
        dependencies.recordRun = { [weak self] run in
            guard let self, let store = self.capture?.store else { return }
            // The agent took a while: capture may have been paused, the screen locked or the app excluded since the checks ran.
            let enabled = self.config.config.screenCapture.enabled, privacy = self.replyDraftPrivacy()
            Task.detached(priority: .utility) { store.keepReplyRun(run, captureEnabled: enabled, privacy: privacy) }
        }
        let controller = ReplyDraftController(privacy: { [weak self] in self?.replyDraftPrivacy() ?? CapturePrivacy() }, dependencies: dependencies)
        replyDraftOverlay = ReplyDraftOverlay(controller: controller)
        return controller
    }()
    private var replyDraftOverlay: ReplyDraftOverlay?
    private var writingStyleLearningRunning = false
    private let replyDraftFallbackPrivacy = CapturePrivacy()
    private lazy var dictationKeys = RecordingKeys(voice: dictation.voice)
    /// Fn hold-to-talk for dictation. Installs its event tap only while the dictation shortcut is "fn".
    private lazy var dictationFn = FnDictationTrigger(
        access: SystemInputMonitoringAccess(), source: FnEventTap(),
        detector: FnKeyDetector(isRecording: { [weak self] in self?.dictation.voice.isBusy ?? false })
    ) { [weak self] action in
        // Safe: FnEventTap adds its run loop source to the main run loop, so this closure runs on the main thread.
        MainActor.assumeIsolated {
            switch action {
            case .start, .stop: self?.dictation.shortcutPressed()
            case .cancel: self?.dictation.cancel()
            }
        }
    }
    private let notifier = Notifier()
    private let installer = HookInstaller()
    var automations: AutomationService!
    /// Runs one chat process for each enabled agent. See `AppDelegate+Agents.swift`.
    var supervisor: AgentSupervisor?
    var agentPets: AgentPets?
    var agentSessionTokens: [String: ChangeToken] = [:]
    /// The pet whose chat is on screen in the window, and so whose session is visible. Nil while the Chat page is not shown.
    var visibleChatAgent: String?
    /// Follows the active agent, so the highlight moves when the user selects another pet.
    var activeAgentToken: ChangeToken?
    var spokenSpeechToken: ChangeToken?
    private var capture: CaptureService?
    private var journal: JournalService?
    /// Brings the weekly review automation in line with Settings and screen capture. Set up with the review.
    private var syncReview: (() -> Void)?
    private var desktop: DesktopService?
    private var desktopApprovals: DesktopApprovals?
    /// The desktop agent: its own shortcut, recorder and loop, apart from the chat. Nil until desktop control is set up.
    var desktopAgent: DesktopAgentController?
    /// The tools of the other devices, offered to this Mac's agent through MCP.
    private var deviceTools: DeviceTools?
    /// Nil until the database is open, a moment after launch.
    private var jobs: JobService?
    private lazy var assistant = makeAssistantContext()
    lazy var spokenMessages = makeSpokenMessages()
    /// A job `jobs_open` asked for while the chat was running the turn that asked. Opened when that turn ends.
    private var jobToOpen: String?
    /// Ghost's memory: the background reflection pass and the search index. Nil until the database is open.
    private var memory: MemoryReflector?
    private var inboxScanner: InboxScanner?
    private var inboxReviewer: InboxReviewer?
    /// Nil until the database is open, a moment after launch.
    private var activity: ActivityLog?
    private var remote: RemoteController?
    private var welcomeBack: WelcomeBack?
    private var brief: TodayAPI?
    /// The inbox store, for the meeting suggestions and the test endpoints. Everything else uses `api.tasks`.
    private var taskStore: TaskStore?
    /// The named voices, shared by the meeting recorder and the regenerator, and kept in step with the change log (`voiceSync`).
    private var voiceStore: VoiceStore?
    private var voiceKeys: VoiceKeyProvider?
    private var voiceSync: SyncVoices?
    /// Logs the coding sessions the Agents views list, so a paired phone shows them with this Mac away.
    private var codingSessionLog: CodingSessionLog?
    /// Logs the open alerts and closes the ones a paired phone dismissed.
    private var alertLog: AlertLog?
    /// Logs the brief and the recap, so a paired phone shows Today with this Mac away.
    private var todayLog: TodayLog?
    /// Logs the pet's mood, bubbles and look, so a paired phone shows the Pet screen with this Mac away.
    private var petStateLog: PetStateLog?
    /// The Mac chat window's state, on top of `ChatAPI`. Built with the API.
    var chatModel: ChatViewModel!
    /// One voice gate and one log of its decisions, shared by voice mode and the desktop helper.
    private lazy var voiceGate = CoreMLVoiceGate.bundled()
    private lazy var voiceGateLog: VoiceGateLog = {
        let log = VoiceGateLog()
        let logger = Logger(subsystem: "ironpet", category: "voice-gate")
        log.onRecord = { decision in
            logger.notice("\(VoiceGateLog.line(for: decision), privacy: .public): \"\(decision.text, privacy: .private)\"")
        }
        return log
    }()
    private lazy var logWindow = AutomationLogWindow(api: { [weak self] in self?.api?.automations })
    private lazy var helperLogWindow = HelperLogWindow(api: { [weak self] in self?.api?.desktop })
    /// Moves the automation clock in test mode (`POST /test/automations/advance`). Zero otherwise.
    private var testClockOffset: TimeInterval = 0
    lazy var announcer = Announcer(notifier: notifier)
    private let updates = UpdateController()
    private var bubblePanel: BubblePanel!
    private var server: EventServer?
    var pet: PetController!
    let menuBar = MenuBarController()
    private let dockIcon = DockIconController()
    /// False while ironpet starts, so a start at login with the pet hidden does not open the window. True on the first switch away or 2 s after launch.
    private var launchSettled = false
    private let meetings = MeetingLibrary()
    private let meeting: MeetingController = { let c = MeetingController(); c.useAppDialogs(); return c }()
    private var meetingPanel: MeetingPanel!
    private var meetingBubbleHidden = false
    private lazy var callPrompt = CallPrompt(
        isEnabled: { ConfigStore.shared.config.meetings.enabled && ConfigStore.shared.config.meetings.offerToRecordCalls },
        isBusy: { [weak self] in self?.meeting.isBusy ?? true },
        isRecording: { [weak self] in self?.meeting.phase == .recording })
    private var callMonitor: CallMonitor?
    /// Suggests recording a room meeting shortly before a calendar event with a location and no call link.
    private lazy var roomSuggester: RoomSuggester = {
        let suggester = RoomSuggester(
            source: EventKitCalendar(),
            isEnabled: { ConfigStore.shared.config.meetings.enabled && ConfigStore.shared.config.meetings.suggestRoomRecordings },
            isBusy: { [weak self] in self?.meeting.isBusy ?? true })
        suggester.show = { [weak self] event in self?.showRoomBubble(event) }
        suggester.withdraw = { [weak self] in self?.announcer.bubbles.dismiss(Self.roomBubbleID) }
        return suggester
    }()
    private var roomJob: RepeatingJob?
    /// Watches for calls while voice notes are on, so a reply is not read aloud over one.
    private lazy var micIgnore = MicIgnoreModel(
        entries: { ConfigStore.shared.config.meetings.ignoredMicApps },
        save: { list in ConfigStore.shared.update { $0.meetings.ignoredMicApps = list } })
    private let speechMic = MicWatch(ignored: { ConfigStore.shared.config.meetings.ignoredMicApps })
    private var meetingBubbleRemoving = false
    private var previousApp: NSRunningApplication?
    private let wispr = WisprBridge()
    private var testControl: TestControl?
    private var timers: [Timer] = []
    private var petTimer: PetTickTimer?
    private var petMoveObserver: NSObjectProtocol?
    private var petResizeObserver: NSObjectProtocol?

    /// Tells the bubble panel which chat is on screen and where its composer is, so it leaves out the bubbles that repeat that chat and
    /// keeps off the text field. Runs on every pet tick and every refresh, so it builds nothing while no chat is on screen, and the
    /// panel redraws only when a value changed.
    private func syncBubbleSuppression() {
        guard let agent = pet.chatOnScreen else {
            if bubblePanel.openChat != nil { bubblePanel.openChat = nil }
            if bubblePanel.avoid != nil { bubblePanel.avoid = nil }
            return
        }
        let approvals = Set(chatSession(agent)?.approvals.map(\.id) ?? [])
        let chat = OpenChat(agentID: agent, approvals: approvals)
        if bubblePanel.openChat != chat { bubblePanel.openChat = chat }
        // The composer's frame matters only while a bubble could cover it.
        let avoid = bubblePanel.hasBubbles ? pet.composerFrame : nil
        if bubblePanel.avoid != avoid { bubblePanel.avoid = avoid }
    }

    /// Background polls that run less often on battery, in Low Power Mode and when the Mac runs hot (`RepeatingJob`).
    private var pollJobs: [RepeatingJob] = []
    private var powerSource: MacPowerSource?

    private func startJob(_ spec: JobSpec, _ action: @escaping @MainActor () -> Void) {
        let job = RepeatingJob(spec, action: action)
        job.start()
        pollJobs.append(job)
    }
    private var cancellables: Set<AnyCancellable> = []
    private var chatStateToken: ChangeToken?
    private var lastChatState: ChatSession.State = .idle
    private var changeTokens: [ChangeToken] = []
    private var shownAppearance: String?
    private var appliedConfig = Config()
    private let config = ConfigStore.shared
    /// Stores publish their changes here. It exists before the API, which needs the database.
    let events = APIEventBus()
    /// The in-process API, built once the database is open.
    var api: IronPetAPI!
    private var onboardingWindow: OnboardingWindow?
    /// Draws a pet for the onboarding pet step on the chosen agent. The app owns it, so it finishes after the window is gone.
    private lazy var petCreation: PetCreation = {
        let creation = PetCreation(creator: JobPetCreator(jobs: { [weak self] in self?.jobs })) { sheet in
            guard let atlas = Atlas.load(sheet) else { throw PetLibrary.ImportError.notAnAtlas(sheet.lastPathComponent) }
            let stem = sheet.deletingPathExtension().lastPathComponent
            let entry = PetEntry(id: PetLibrary.standardized(sheet.path), name: PetLibrary.displayName(forStem: stem), url: sheet, atlas: atlas)
            PetAPI.live.select(entry)
            return entry.name
        }
        creation.onChange = { [weak self] state in self?.petCreationChanged(state) }
        return creation
    }()
    private lazy var onboardingHost = FirstRunHost(spawner: platform.processes, creation: petCreation)
    private lazy var telegram = TelegramBridge(
        client: TelegramAPI(token: { [telegramTokens] in telegramTokens.load() }), host: api.chat, tokens: telegramTokens,
        storage: .init(
            users: { ConfigStore.shared.config.telegram.allowedUsers },
            add: { user in ConfigStore.shared.update { $0.telegram.allowedUsers.append(user) } },
            remove: { id in ConfigStore.shared.update { $0.telegram.allowedUsers.removeAll { $0.id == id } } },
            offset: { UserDefaults.standard.integer(forKey: "telegramOffset") },
            setOffset: { UserDefaults.standard.set($0, forKey: "telegramOffset") }),
        voiceEnabled: { ConfigStore.shared.config.voice.enabled },
        transcribe: { [weak self] audio, name in
            guard let self else { throw APIError.unavailable("ironpet is not ready") }
            return try await self.api.voice.transcribe(TranscribeRequest(audio: audio, fileName: name, mime: TelegramVoice.mime(for: name)))
        },
        petName: { ConfigStore.shared.config.pet.name })
    private lazy var settingsWindow = SettingsWindow(model: settingsModel)
    lazy var settingsModel = SettingsModel(actions: .init(
        suspendHotKeys: { [weak self] suspended in self?.suspendShortcuts(suspended) },
        buildPet: { [weak self] description in self?.requestPet(description) }
    ), announcer: announcer, telegram: telegram)

    /// Hands the platform adapters to the objects built before the database opens. The rest get theirs where they are built.
    private func wirePlatform() {
        store.appInfo = platform.appInfo
        chat.spawner = platform.processes
        announcer.urlOpener = platform.opener
        chat.speech.voiceKey = voiceKey
        let keyCache = MeetingController.KeyCache(voiceKey: voiceKey)
        let voiceKeys = VoiceKeyProvider(key: VoiceStoreKey(store: platform.secrets))
        self.voiceKeys = voiceKeys
        let voiceStore = VoiceStore(url: VoiceStore.defaultURL, key: { voiceKeys.current() })
        voiceStore.keyReady = { voiceKeys.isLoaded }
        voiceStore.keyProvider = voiceKeys
        self.voiceStore = voiceStore
        for owner in [meeting] {
            owner.spawner = platform.processes
            owner.keyCache = keyCache
            owner.voiceStore = voiceStore
        }
        meetings.regenerator.spawner = platform.processes
        meetings.regenerator.keyCache = keyCache
        meetings.regenerator.diarizer = meeting.diarizer
        meetings.regenerator.decodeAudio = { try AACMeetingAudio.writeChunks(from: $0, into: $1) }
        meetings.regenerator.speakerModelsReady = { MainActor.assumeIsolated { SpeakerModels.shared.isReady } }
        meetings.regenerator.voiceStore = voiceStore
        meetings.importer.transcoder = platform.audio
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        warmOnDeviceVoice()
        // Next turn, so the auto-hidden window and the helper-hidden windows are back and count as shown.
        DispatchQueue.main.async { [weak self] in self?.applyActivationRule() }
    }

    func applicationDidResignActive(_ notification: Notification) { launchSettled = true }

    /// With the pet hidden, switching to ironpet (Cmd+Tab) opens the window like any other app. Bubbles and approvals never activate
    /// the app, so only the user's switch gets here.
    private func applyActivationRule() {
        let registry = OwnWindowRegistry.shared
        let action = ActivationWindowRule.decide(
            petShown: config.config.window.showPet, launchSettled: launchSettled,
            coveringWindowShown: registry.hasCoveringWindow(minimised: false),
            coveringWindowMinimised: registry.hasCoveringWindow(minimised: true),
            modalUp: NSApp.modalWindow != nil)
        switch action {
        case .nothing: break
        case .deminiaturise: bringForwardMinimisedWindow()
        case .reopenWindow: reopenWindow()
        }
    }

    private func bringForwardMinimisedWindow() {
        guard let window = OwnWindowRegistry.shared.coveringWindows(minimised: true).first else { return }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        if window === pet.window { pet.window.focusInput() }
    }

    /// Loads the chosen on-device transcription model in the background, so the first dictation does not wait for it. Whisper's first load
    /// on a Mac includes Core ML's compile, which Settings shows as "Preparing Whisper for this device…". A model that is not downloaded is
    /// skipped, and the user's choice is read again at each call, so it covers a switch of engine too.
    func warmOnDeviceVoice() {
        let voice = ConfigStore.shared.config.voice
        guard voice.provider == .onDevice else { return }
        Task(priority: .utility) { @MainActor in await OnDeviceVoiceModels.shared.warmUp(model: voice.transcriptionModel) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Off unless IRONPET_MAIN_THREAD_PROBE names a file. scripts/main_thread_bench.py sets it.
        MainThreadProbe.startIfRequested()
        // Older builds kept the voice button mode. The button no longer switches, so drop the saved value.
        UserDefaults.standard.removeObject(forKey: LegacyVoiceButton.defaultsKey)
        NSApp.mainMenu = makeMainMenu()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.launchSettled = true }
        config.events = events
        let power = MacPowerSource()
        powerSource = power
        PowerState.shared.use(power)
        // Light or dark from Settings → General, applied app-wide. "System" clears the override and follows macOS.
        // The signal fires before `config` changes, so the new value is read one main-actor turn later.
        let applyAppearance = { [weak self] in
            guard let self, config.config.window.appearance != shownAppearance else { return }
            let name = config.config.window.appearance
            shownAppearance = name
            NSApp.appearance = name == "light" ? NSAppearance(named: .aqua)
                : name == "dark" ? NSAppearance(named: .darkAqua) : nil
        }
        applyAppearance()
        changeTokens.append(config.changes.observe { DispatchQueue.main.async { applyAppearance() } })
        store.events = events
        signals.events = events
        announcer.bubbles.events = events
        meeting.events = events
        wirePlatform()
        // Creating the models object registers the on-device engine when both models are on disk. Without this, voice
        // would report "not set up" after a restart until Settings, Voice was opened.
        let voiceModels = OnDeviceVoiceModels.shared
        voiceModels.engineReady = { WakeWordController.shared.speechModelReady() }
        // The models object registers the engine while it is made, before this closure exists, so the wake word is told here.
        if voiceModels.transcriptionReady { WakeWordController.shared.speechModelReady() }
        warmOnDeviceVoice()

        announcer.openSession = { [weak self] id in self?.openSession(id) }
        announcer.openChat = { [weak self] in self?.showChat() }
        announcer.openAgentChat = { [weak self] id in self?.openAgentChat(id) }
        announcer.ask = { [weak self] prompt in self?.ask(prompt) }
        announcer.decide = { [weak self] id, allow in
            guard let self else { return }
            if backgroundPermissions.has(id) { backgroundPermissions.answer(id, allow: allow) } else if !(api?.chats.decide(id: id, allow: allow) ?? false) { chat.decide(id: id, allow: allow) }
        }
        _ = backgroundPermissions.observe(raised: { [weak self] request in
            self?.announcer.backgroundPermission(request) { option in self?.backgroundPermissions.answer(request.id, optionID: option) }
        }, resolved: { [weak self] id, _ in self?.announcer.clearApproval(id: id) })
        announcer.automationAction = { [weak self] ids, snooze in self?.automations.notificationAction(ids: ids, snooze: snooze) }
        notifier.start()
        // Resolving the login-shell PATH runs the user's shell, so do it before the first chat needs it.
        LoginShell.prepare(spawner: platform.processes)
        BuiltinAgent.keys = BuiltinAgentKeys(store: platform.secrets, registry: apiKeys)
        loadBenchKey()
        // A key that is replaced or picked changes what Composio signs in with, so it reads its credential again.
        apiKeys.didChange = { [weak self] in
            guard let self else { return }
            Task { await self.composio.reloadCredential() }
            // The migration below can change keys before `api` exists, and `telegram` reads `api.chat`.
            if self.api != nil { self.telegram.refreshToken() }
        }
        // Moves the keys of earlier versions into the list. A key is deleted from its old place only after the new copy reads back.
        Task { [apiKeys] in _ = await apiKeys.migrate() }
        BuiltinAgentSetup.shared.spawner = platform.processes
        ChatGPTAccount.shared.configure(
            store: ChatGPTCredentialStore(store: TelegramAPI.testMode ? InMemorySecretStore() : platform.secrets),
            browser: { ChatGPTBrowserSignIn.browser() }
        )
        Task { await ChatGPTAccount.shared.loadCredential() }
        ClaudeAgentSetup.shared.spawner = platform.processes
        // Keeps IronPet-managed agents current: one release check a day, before any chat has started them.
        Task { await BuiltinAgentSetup.shared.updateIfDue() }
        Task { await ClaudeAgentSetup.shared.updateIfDue() }
        store.onAttention = { [weak self] session in
            if let event = ActivityEvent.session(session) { self?.activity?.record(event) }
            // A job waits for input only on an approval, which has its own bubble.
            guard session.source != .job || session.status != .needsInput else { return }
            self?.announcer.session(session)
            self?.testControl?.recordAttention(session)
        }

        signals.onNew = { [weak self] signal in
            self?.announcer.signal(signal)
            self?.testControl?.recordNotified(signal)
        }

        pet = PetController(store: store, signals: signals)
        DesktopOwnInput.shared.pointerBusyChanged = { busy in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .desktopPointerBusyChanged, object: busy) }
        }
        pet.onAsk = { [weak self] prompt in self?.ask(prompt) }
        pet.onSay = { [weak self] text in self?.announcer.say(text) }
        pet.onTellGhost = { [weak self] text in self?.sendToChat(text, show: true, title: "Tasks", busyBody: "Send it to the chat?") }
        pet.onOpenThread = { [weak self] id in
            guard let self, let thread = ThreadStore.header(id) else { return }
            self.chat.open(thread)
            self.showChat()
        }
        pet.onOpenSession = { [weak self] id in self?.openSession(id) }
        pet.onOpenJob = { [weak self] id in self?.openJob(id) }
        bubblePanel = BubblePanel(store: announcer.bubbles, keepOnTop: config.config.window.keepOnTop, meetings: { [weak self] in self?.api.meetings })
        pet.extraMenuItems = { [weak self] in self?.hookMenuItems() ?? [] }
        pet.chatMood = { [weak self] in self?.chat.mood }
        pet.voiceMood = { [weak self] in self?.spokenMessages.recorder.mood }
        pet.onChatToggle = { [weak self] in self?.toggleChat(agent: AgentOwner.defaultID) }
        pet.onSelectPet = { [weak self] id in self?.selectAgent(id) }
        menuBar.onLeftClick = { [weak self] in self?.toggleChat() }
        menuBar.makeMenu = { [weak self] in self?.makeMenuBarMenu() ?? NSMenu() }
        pet.windowModel.pickerActions = PickerAppActions(
            newChat: { [weak self] in self?.newChat(nil) },
            voiceNote: { [weak self] in
                self?.showActiveChat()
                self?.chatModel.voice.shortcutPressed()
            },
            spokenMessage: { [weak self] in self?.spokenMessages.press() },
            dictation: { [weak self] in self?.dictation.shortcutPressed() },
            askAboutWindow: { [weak self] in self?.captureScreen(region: false) },
            askAboutRegion: { [weak self] in self?.captureScreen(region: true) },
            meeting: { [weak self] in self?.toggleMeeting() },
            desktopAgent: { [weak self] in self?.desktopAgent?.press() },
            fillField: { [weak self] in self?.replyDraft.press() },
            openSettings: { [weak self] tab in self?.showSettings(tab: tab) },
            copyVersion: { [weak self] in self?.copyVersion(nil) },
            checkForUpdates: { [weak self] in self?.checkForUpdates(nil) },
            about: { [weak self] in self?.showAbout(nil) })
        pet.onCapture = { [weak self] region in self?.captureScreen(region: region) }
        pet.chat = chat
        // Once the app is up: delete old session transcripts past their retention, and move an oversized chat to a fresh session.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            self?.chat.pruneOldSessions()
            self?.chat.rolloverIfDue()
        }
        applyPetVisibility(config.config.window.showPet, initial: true)

        wispr.onDictation = { [weak self] text in self.flatMap { $0.pet.windowModel.selectedChat(fallback: $0.chatModel) }?.receiveDictation(text) }
        pet.onChatShown = { [weak self] shown in self?.chatShown(shown) }
        pet.onWindowClosed = { [weak self] in self?.restorePreviousApp() }
        meeting.onLabelSpeakers = { [weak self] in self?.showSettings(tab: "meetings") }
        announcer.bubbles.onDismissed = { [weak self] id in self?.meetingBubbleClosed(id) }
        pet.onRecordingClick = { [weak self] in self?.showMeetingBubble() }
        meeting.onSummaryReady = { [weak self] url in
            if let self, self.meeting.isRoom { self.meetings.regenerator.rememberVoices(meetingID: url.deletingLastPathComponent().lastPathComponent, self.meeting.speakerTable.speakers) }
            self?.memorySawMeeting(url.deletingLastPathComponent(), agent: self?.meeting.lastSummaryRequest?.agent)
            self?.activity?.record(.meetingSummary(url))
            self?.announcer.meetingSummary(url)
            self?.meetings.reload()
            self?.testControl?.recordMeetingNotified(url)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                self?.suggestTasks(fromSummary: text, meeting: url.deletingLastPathComponent())
            }
        }
        meeting.onSpeakerNamed = { [weak self] name, folder in
            self?.memorySpeakerNamed(name, in: folder, agent: self?.meeting.lastSummaryRequest?.agent)
        }
        meeting.onOpenInChat = { [weak self] files in self?.openMeetingInChat(files) }
        meetings.onDeleted = { folder in EntityMemoryStore.shared.index.removeMeeting(folder) }
        meetings.onSpeakerNamed = { [weak self] name, folder in
            self?.memorySpeakerNamed(name, in: folder, agent: nil)
        }
        // The job host files the action items of a summary another device made. A first sync of old meetings files nothing: only a
        // meeting from the last two days is read.
        meetings.onSyncedSummary = { [weak self] folder, text in
            guard let started = MeetingLibrary.date(folderName: folder.lastPathComponent), started.timeIntervalSinceNow > -2 * 86_400 else { return }
            self?.suggestTasks(fromSummary: text, meeting: folder)
        }
        meetings.regenerator.onReplaced = { [weak self] replaced in
            self?.memorySawMeeting(replaced.folder, agent: replaced.agent)
            self?.meetings.reload()
            // The scan files each item once. One the user skipped or removed does not come back.
            self?.suggestTasks(fromSummary: replaced.summary, meeting: replaced.folder, agent: replaced.agent)
        }
        meeting.regenerateSummaryOf = { [weak self] folder in
            guard let self, let record = MeetingLibrary.record(folder) else { return false }
            return await self.meetings.regenerator.regenerate(record, mode: .summaryOnly)
        }
        if TestControl.isEnabled {
            // No dialog may block an automated run.
            meeting.confirmConsent = { true }
        }
        startCallMonitor()
        syncRoomSuggestions()
        syncWakeWord()
        let quiet = Presence(
            meetingActive: { [weak self] in self?.meeting.isRecording ?? false },
            detectedCalls: { [weak self] in self?.callMonitor.flatMap { $0.isRunning ? $0.detector.activeApps : nil } },
            micCalls: speechMic.calls)
        chat.isQuiet = quiet.isPresent
        syncSpeechQuiet()
        chat.onAttention = { [weak self] title in
            self?.activity?.record(.chatFinished(title))
            self?.announcer.chat(title)
        }
        chat.onApprovalNeeded = { [weak self] approval in
            self?.announcer.approval(id: approval.id, title: approval.title, detail: approval.detail)
        }
        chat.onFormNeeded = { [weak self] title, detail in self?.announcer.chat(title, detail: detail) }
        chat.onApprovalResolved = { [weak self] id in self?.announcer.clearApproval(id: id) }
        chat.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.pet.refreshMood() }
            .store(in: &cancellables)
        appliedConfig = config.config
        DesktopInterruptWords.current = Self.interruptWords(in: config.config)
        changeTokens.append(config.changes.observe { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.config.config != self.appliedConfig else { return }
                let previous = self.appliedConfig
                self.appliedConfig = self.config.config
                self.apply(config: self.config.config, previous: previous)
            }
        })

        setUpAutomations()
        // After the API exists: the settings model builds the Telegram bridge over `api.chat`.
        if let combined = platform.secrets as? CombinedSecretStore, !TelegramAPI.testMode {
            settingsModel.keychainAccess.attach(combined)
            settingsModel.keychainAccess.onUnlocked = { [weak self] in
                guard let self else { return }
                await self.telegram.grantKeychainAccess()
                await self.api.syncClients?.grantKeychainAccess()
                _ = await self.apiKeys.migrate()
                await self.composio.reloadCredential()
            }
            // One Keychain item holds every secret. This reads it without a prompt and moves what earlier versions saved one by one
            // into it. An old item is deleted only after the combined item reads back. What needs the user waits for the button.
            Task.detached { combined.migrateLegacy(allowingPrompt: false) }
        }
        // After the API exists: the hotkeys read the settings model, which builds the Telegram bridge over `api.chat`.
        registerHotKeys()
        globalHotKeys.startObserving()
        _ = recordingKeys // Starts following the recording phase.
        _ = dictationKeys
        setUpAgents()
        // These read `api`, which `setUpAutomations()` builds.
        settingsModel.voice = api.voice
        api.attach(telegram: telegram)
        api.attach(speechModels: MacSpeechModels())
        telegram.onPairingRequest = { [weak self] request in
            self?.announcer.telegramPairing(request, allow: { self?.telegram.allow(request.id) },
                                            deny: { self?.telegram.deny(request.id) })
        }
        telegram.onPairingResolved = { [weak self] id in self?.announcer.clearTelegramPairing(id: id) }
        if config.config.telegram.enabled { telegram.setEnabled(true) }
        do {
            try startServer()
        } catch {
            showError("ironpet could not start the agent watcher", error)
        }
        if OnboardingWindow.isNeeded {
            showOnboarding()
        } else {
            // Refresh the chosen hooks so they match this version of the app.
            setHooks(installed: hookAgents(in: config.config), quietly: true)
        }
        pet.setAgentsTracked(config.config.integrations.trackAgents)

        // One timer for the pet. It sleeps until the next frame boundary, and for a second while the pet sleeps, is hidden or
        // has Reduce Motion on. A mood change, a drag, the pet showing or its window moving wakes it at once.
        var follower = AnchorFollower()
        let petTimer = PetTickTimer { [weak self] in
            guard let self else { return PetFrameClock.heartbeat }
            let showPet = self.config.config.window.showPet
            var delay = PetFrameClock.heartbeat
            if showPet {
                delay = self.pet.tick()
            } else {
                self.pet.resetTickClock()
            }
            let anchor = showPet ? self.pet.panel.frame : self.menuBar.anchorFrame
            let rect = DesktopRect(x: anchor.origin.x, y: anchor.origin.y, width: anchor.width, height: anchor.height)
            follower.update(rect, anchoredToMenuBar: !showPet) { _, _ in
                self.bubblePanel.follow(anchor, anchoredToMenuBar: !showPet)
                self.desktopAgent?.followPet(anchor)
            }
            self.syncBubbleSuppression()
            return delay
        }
        self.petTimer = petTimer
        pet.onNeedsTick = { [weak petTimer] in petTimer?.kick() }
        petMoveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: pet.panel, queue: .main) { [weak petTimer] _ in
            MainActor.assumeIsolated { petTimer?.kick() }
        }
        petResizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: pet.panel, queue: .main) { [weak petTimer] _ in
            MainActor.assumeIsolated { petTimer?.kick() }
        }
        petTimer.start()
        startJob(BackgroundJobs.bubbleStoreSweep) { [weak self] in
            self?.store.sweep()
        }

    }

    /// Builds the automation service: the file, the clock and the places an automation can show or run something.
    private func setUpAutomations() {
        // Before the engine and the away checks: they read the idle time from this client's session.
        registerLocalClient()
        // The app's one database. Features add their migrations to this list, in version order.
        let database = Database.open(path: Paths.root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        // Scripts that came from another computer name its home folder. Fix them before the automation and dashboard stores read their
        // files (`DataFolderPaths`).
        DataFolderPaths.rewrite(database: database)
        let store = AutomationStore()
        // After the store has copied `mail-calendar.md` into a kept automation.
        PromptStore.removeUnknown()
        HeartbeatRemoval.runOnce(store: store)
        let engine = AutomationEngine(env: .init(
            now: { [weak self] in Date().addingTimeInterval(self?.testClockOffset ?? 0) },
            presence: SessionPresence(registry: clients, local: platform.presence),
            isAgentWorking: { [weak self] in
                guard let self else { return false }
                return self.chat.state == .running || self.store.sessions.values.contains { $0.status == .running }
            },
            isBusy: { [weak self] in
                guard let self else { return false }
                return self.chat.isVisible || !self.chat.approvals.isEmpty || self.store.summary.status == .needsInput
            },
            isQuiet: { [weak self] in
                guard let self else { return false }
                return !self.config.config.nudges.allowsReminder(at: Date().addingTimeInterval(self.testClockOffset))
            },
            spawner: platform.processes))
        engine.timing = { [config] in
            let r = config.config.reminders
            return .init(idleResetMinutes: r.idleResetMinutes, snoozeMinutes: r.snoozeMinutes)
        }
        UsageStore.shared = UsageStore(database: database)
        DesktopUsageReporter.live = DesktopUsageReporter(
            store: { UsageStore.shared },
            prices: DesktopPriceList(database: database, fetcher: URLSessionPriceFetcher()))
        // The word list is in the database and syncs. The old word-list.json is read into it once.
        let words = WordListStore(database: database, legacyURL: WordListStore.defaultURL)
        VoiceVocabulary.shared = VoiceVocabulary(wordList: words)
        let chatState = ChatStateStore(database: database)
        ChatStateStore.shared = chatState
        let writingStyle = WritingStyleStore(database: database)
        WritingStyleStore.shared = writingStyle
        voiceStore?.attach(database: database)
        ThreadStore.database = database
        MeetingStore.database = database
        // One-time storage cleanup (#1148): migrates legacy files & UserDefaults keys into config.json / ironpet.db,
        // verifies each migrated item, and deletes the old source and leftovers.
        let migration = StorageMigration.run(database: database, chatState: chatState, writingStyle: writingStyle, voiceStore: voiceStore)
        if migration.migratedDesktopSettings || migration.migratedPetOrigins > 0 { config.reload() }
        if migration.migratedPetOrigins > 0 { pet.applySavedOrigin() }
        // The chat was built before the database was set, so it reads its last thread and Previous chats now, after the migration.
        chat.loadThreadsAfterLaunch()
        // Chats and meetings are files: the change log logs them as they are saved, and catches up here on any it missed.
        let syncFiles = SyncFiles(database: database)
        SyncFiles.shared = syncFiles
        // A database from before pruning is pruned and shrunk once, off the main thread.
        database.compactHistoryInBackground { try SyncLog.pruneReplacedDashboards($0, limit: 5000) }
        // Named voices sync to the paired devices. The log holds each voiceprint sealed under the voice store's key.
        // The key loads on a background queue and without a dialog. When the Keychain would ask, the voices stay locked until a
        // meeting or Settings needs them, and the catch-up runs then.
        if let voiceStore, let voiceKeys {
            let sync = SyncVoices(database: database, store: voiceStore, catchUp: false)
            voiceSync = sync
            voiceKeys.didLoad = {
                _ = StorageMigration.migrateVoices(root: Paths.root, legacyFile: VoiceStore.defaultURL, voiceStore: voiceStore)
                sync.catchUp()
                Task { @MainActor in VoiceVocabulary.shared.wordList.catchUp() }
            }
            if sync.needsCatchUp { voiceKeys.warm(allowingPrompt: false) }
        }
        syncFiles.scheduleCatchUp(threads: ThreadStore.directory, meetings: Paths.meetings)
        let sessionLog = CodingSessionLog(database: database, store: self.store)
        codingSessionLog = sessionLog
        sessionLog.start()
        let alertLog = AlertLog(database: database, store: signals)
        self.alertLog = alertLog
        alertLog.start()
        // Agent 1's chat restored its thread just above, before the log was open, so the thread it shows is logged here (sync step 4).
        syncFiles.current(agent: chat.ownerAgentID, thread: chat.threadID)
        // The automation store read its file before the change log was open: this read logs what changed since the last launch.
        store.reload(force: true)
        let log = ActivityLog(database: database)
        activity = log
        let tasks = TaskStore(database: database)
        taskStore = tasks
        changeTokens.append(tasks.changes.observe { [weak self] in
            DispatchQueue.main.async { self?.refreshMenuBarState() }
        })
        refreshMenuBarState()
        let service = AutomationService(store: store, engine: engine, database: database)
        tasks.onAdded = { [weak service] items in service?.inboxItemsAdded(items) }
        tasks.onDone = { [weak self] item in self?.activity?.record(.taskDone(item)) }
        let notificationStore = NotificationStore(database: database)
        // Agent 1 takes over the chat settings an older build kept in UserDefaults and config.json, once, before anything reads them.
        let agentRegistry = AgentRegistry(database: database)
        agentRegistry.adoptLegacySettings(pet: config.config.pet)
        chat.attach(registry: agentRegistry)
        api = IronPetAPI(stores: .init(tasks: tasks, automations: service, signals: signals, bubbles: announcer.bubbles, notifications: notificationStore, sessions: self.store, chat: chat, meeting: platform.meetings, meetingLibrary: meetings, config: config, speech: platform.speech, petAssets: platform.pets, files: platform.files, usage: UsageStore.shared, permissions: backgroundPermissions, nodeID: NodeIdentity.nodeID(in: database), agents: agentRegistry, dashboards: DashboardStore(), spawner: platform.processes, writingStyle: .shared), events: events, clients: clients)
        // After `api`: it reads `settingsModel`, whose Telegram bridge needs `api.chat`.
        startUpdates(database: database)
        pet.tasks = api.tasks
        pet.dashboards = api.dashboards
        pet.notifications = NotificationsModel(api: api.notifications, events: events)
        announcer.notifications = notificationStore
        announcer.openNotification = { [weak self] id in self?.pet.openNotification(id) }
        announcer.showNotifications = { [weak self] in self?.pet.showWindow(.notifications) }
        pet.alerts = api.alerts
        api.attach(assistant: assistant)
        api.session.serverVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        api.attach(memory: { [weak self] in self?.memoryServices })
        api.attach(records: RecordRefs(database: database))
        api.attach(sync: database)
        api.attach(alertLog: alertLog)
        let todayLog = TodayLog(database: database, today: api.today)
        self.todayLog = todayLog
        api.attach(todayLog: todayLog)
        todayLog.start()
        let petStateLog = PetStateLog(database: database, api: api, events: events)
        self.petStateLog = petStateLog
        petStateLog.start()
        api.attach(jobHost: database, thisName: { RemoteController.machineName(SettingsAPI.live.config.remote.machineName) })
        // After `attach(sync:)`. `--test-mode` keeps the peer tokens in memory, where a Keychain dialog would block an automated run.
        api.attach(syncClients: TelegramAPI.testMode ? InMemorySecretStore() : platform.secrets, database: database,
                   deviceName: { RemoteController.machineName(SettingsAPI.live.config.remote.machineName) },
                   audioEncoder: AACMeetingAudio())
        // Local housekeeping, not a job: each device deletes the audio it holds once it is older than the Keep recordings limit. It runs
        // now, so meetings recorded before the setting existed are covered, and then once a day.
        api.meetings.removeExpiredAudio()
        timers.append(Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.api.meetings.removeExpiredAudio() }
        })
        api.attach(meetingProcessing: database, decode: { try AACMeetingAudio.decode($0) })
        // Meetings the last run left unfinished. Only the job host makes meeting text; another Mac leaves it to the host.
        if api.runsJobs { Task { await api.meetings.finishUnfinished() } }
        meeting.processesHere = { [weak self] in self?.api?.runsJobs ?? true }
        pet.agents = api.agents
        chatModel = ChatViewModel(api: api.chat, voiceAPI: api.voice, events: events)
        chatModel.voice.voiceKey = voiceKey
        chatModel.spokenRecorder = spokenMessages.recorder
        chatModel.toggleSpoken = { [weak self] in
            guard let spoken = self?.spokenMessages else { return }
            // A tap on the red button ends voice mode and sends nothing, like Esc. Otherwise it starts listening.
            if spoken.recorder.isActive { spoken.recorder.cancel() } else { spoken.press() }
        }
        chatModel.pressSpoken = { [weak self] in self?.spokenMessages.press() }
        WakeWordController.shared.attachVoiceNotes([chatModel.voice, dictation.voice])
        chatModel.voice.isEnabled = { [weak self] in ConfigStore.shared.config.voice.enabled && !(self?.dictation.voice.isBusy ?? false) }
        api.voice.voiceKey = voiceKey
        api.apiKeys = apiKeys
        APIKeys.live = apiKeys
        settingsModel.apiKeys = apiKeys
        api.voice.transcoder = platform.audio
        // The settings model needs the API (through the Telegram bridge), so it is wired here and not in `wirePlatform`.
        settingsModel.platform = platform
        api.attach(permissionsFrom: platform)
        settingsModel.permissions = api.permissions
        if let permissions = api.permissions {
            api.attach(deviceApps: DeviceAppsAPI(state: deviceAppsState, device: deviceCalendarStore, permissions: permissions))
        }
        settingsModel.deviceApps = api.deviceApps
        settingsModel.composio = composio
        settingsModel.connections = connections
        settingsModel.connectFlow = connectFlow
        pet.chatModel = chatModel
        pet.meetingsAPI = api.meetings
        pet.events = events
        api.pet.stateProvider = { [weak pet] in pet?.state ?? PetState(mood: PetMood.idle.rawValue, badge: 0) }
        api.pet.accentProvider = { MacAccent.current() }
        api.pet.trickNames = { PetController.Trick.allCases.map(\.rawValue) }
        api.pet.trickHandler = { [weak pet] name in
            guard let trick = PetController.Trick(rawValue: name), let pet else { return false }
            pet.perform(trick)
            return true
        }
        settingsModel.pets.api = api.pet
        let remoteController = RemoteController(api: api, settings: api.settings, database: database, bubbles: announcer.bubbles,
                                                chime: { NSSound(named: "Pop")?.play() }, activity: log)
        remote = remoteController
        settingsModel.remote = remoteController
        remoteController.reconcile()
        api.meetings.askHandler = { [weak self] files in self?.openMeetingInChat(files) }
        meetingPanel = MeetingPanel(controller: api.meetings)
        meeting.onChange = { [weak self] in self?.syncMeetingPanel() }
        // The meeting's microphone opens after this, so the wake phrase's closes first (`quietReason` counts a starting meeting).
        meeting.willOpenMicrophone = { WakeWordController.shared.listener.checkQuietNow() }
        settingsModel.meeting = api.meetings
        api.agents.focusHandler = { [weak pet] session in pet?.jump(to: session) }
        api.agents.isAppInstalled = Editors.isInstalled
        api.agents.askHandler = { [weak self] prompt in self?.ask(prompt) }
        api.alerts.askHandler = { [weak self] prompt in self?.ask(prompt) }
        setUpWelcomeBack(log, tasks: tasks)
        pet.settings = settingsModel
        pet.onSettings = { [weak self] in self?.showSettings(tab: nil) }
        pet.onScreenSettings = { [weak self] in self?.showSettings(tab: "screen") }
        pet.onMemorySettings = { [weak self] in self?.showSettings(tab: "memory") }
        settingsModel.showScreenSection = { [weak self] in self?.pet.showWindow(.screen) }
        settingsModel.showMemorySection = { [weak self] in self?.pet.showWindow(.memory) }
        setUpScreenCapture(database)
        setUpDesktopControl()
        setUpDeviceTools()
        ChatDevices.connectedDesktops = { [weak self] in Set(self?.remote?.server?.toolChannels.reachable.map(\.id) ?? []) }
        service.deviceCommands = DeviceCommands(channels: { [weak self] in self?.remote?.server?.toolChannels },
                                                devices: { [weak self] in self?.remote?.service.store.devices() ?? [] })
        setUpMemory(database)
        setUpJournal(database)
        setUpInboxScan(database, tasks: tasks)
        setUpJobs(database, tasks: tasks)
        setUpReview(database, tasks: tasks, service: service)
        setUpInboxReview(database, tasks: tasks)
        service.notifications = notificationStore
        service.latestThread = { ThreadStore.latest(automation: $0)?.id }
        service.notice = { [weak self] notice in
            if let event = ActivityEvent.automationNotice(notice) { self?.activity?.record(event) }
            self?.announcer.automation(notice)
        }
        service.dismissNotice = { [weak self] id in self?.announcer.bubbles.dismiss(id) }
        service.alert = { [weak self] signal, notify in
            if notify { self?.activity?.record(.alertOpened(signal)) }
            self?.signals.add(signal, notify: notify)
        }
        service.resolveAlert = { [weak self] id in
            guard let self else { return }
            if let signal = signals.signals.first(where: { $0.id == id }) { activity?.record(.alertResolved(signal)) }
            signals.dismiss(id)
        }
        // Alerts the user has not dismissed come back after a restart, quietly. Dismissing one clears its stored payload.
        signals.restore(service.engine.state.openAlerts())
        signals.onDismiss = { [state = service.engine.state] id in state.closeAlert(signalID: id) }
        signals.reportIfUnavailable(database)
        service.nudge = { [weak self] moods in self?.pet.nudge(moods, each: moods == [.done] ? 3 : 4) }
        service.suggested = { [weak self] added in self?.offerSuggestions(added) }
        let workspace = store.paths.workspace
        // Not read by memory: this restricted run is for prompts with item text from outside, and its answer is built from that text.
        let spawner = platform.processes
        service.runPrompt = { automation, prompt in await AutomationPrompt.run(automation, prompt: prompt, workspace: workspace, spawner: spawner) }
        service.forkSource = { [weak self] automation in
            guard let chat = self?.chat, chat.agent.id == AutomationPrompt.agentID(automation) else { return nil }
            return chat.sessionID
        }
        service.postNotice = { [weak self] kind, title, text, triggers in
            self?.chat.postSystemNotice(kind: kind, text: text, title: title, triggersTurn: triggers)
        }
        service.runSession = { [weak self, weak service] automation, prompt, fork in
            let agent = AutomationPrompt.agentID(automation)
            let result = await AutomationSession.run(automation, prompt: prompt, workspace: workspace, spawner: spawner, fork: fork,
                                                     onNote: { service?.record(automation.id, "warning", $0) },
                                                     permissions: self?.backgroundPermissions)
            self?.chat.refreshHistory()
            if case .success(let answer) = result { self?.memorySawAutomation(automation.id, answer: answer, agent: agent) }
            return result
        }
        chat.onAutomationAnswer = { [weak self] id, answer in
            guard let self else { return }
            self.memorySawAutomation(id, answer: answer, agent: self.chat.agent.id)
        }
        chat.quietReply = { [weak store] id in store?.automations.first { $0.id == id }?.action.quietReplies }
        setUpBrief(service, tasks: tasks)
        service.sendToChat = { [weak self] id, message in self?.chat.submitFromAutomation(message, automation: id) ?? false }
        service.chatRunPending = { [weak self] id in self?.chat.hasAutomationRun(id) ?? false }
        chat.onAutomation = { [weak service] id, event in service?.chatOutcome(id, event) }
        automations = service
        settingsModel.automations = api.automations
        settingsModel.agentRecords = api.agentRecords
        settingsModel.prompts = api.prompts
        settingsModel.writingStyle = api.writingStyle
        settingsModel.showLogs = { [weak self] id in
            // The log is a normal window, so it would open behind the floating ironpet window.
            self?.pet.closeWindow()
            self?.logWindow.show(automation: id)
        }
        service.logRetentionDays = { [config] in config.config.automations.logRetentionDays }
        service.autoFixEnabled = { [config] in config.config.automations.autoFix }
        service.autoApproveEnabled = { [config] in config.config.automations.autoApprove }
        service.autoApproveBubblesEnabled = { [config] in config.config.automations.autoApproveBubbles }
        service.requestFix = { [weak self] automation, trigger, error in
            self?.sendToChat(AutomationAgentPrompts.fix(automation, trigger: trigger, error: error), show: false,
                             title: "\(automation.name) failed", busyBody: "Ask \(self?.chat.agent.name ?? "the agent") to fix it?")
        }
        settingsModel.createWithAgent = { [weak self] request in
            self?.sendToChat(AutomationAgentPrompts.newAutomation(request), show: true, title: "New automation", busyBody: "Send it to the chat?")
        }
        service.start()
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.automations.engine.tick()
                // Pet sheets and the custom background change on disk: tell clients that cache them.
                self?.api.pet.checkAssets()
            }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.automations.engine.tick() }
        // Update installed skills, and offer the others once the first-run window is out of the way.
        if !TestControl.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.checkSkills() }
        }
    }

    /// Background jobs (`jobs_start`): rows in the Agents section, Allow and Deny bubbles for their approvals, and their
    /// threads in the chat.
    private func setUpJobs(_ database: Database, tasks: TaskStore) {
        let service = JobService(database: database)
        service.spawner = platform.processes
        service.currentAgent = { [weak self] in self.map { ($0.chat.agent, $0.chat.model) } }
        service.onChange = { [weak self, weak service] job in
            self?.store.setJob(Job.sessionKey(job.id), job.agentSession)
            self?.spokenMessages.jobChanged(job)
            if let service { self?.chat.syncJobs(service.jobs) }
        }
        chat.jobStopper = { [weak service] id in _ = try? service?.stop(id) }
        service.onThreadSaved = { [weak self] thread in self?.chat.threadSaved(thread) }
        service.permissions = backgroundPermissions
        service.sessionBusy = { [weak self] thread in self.map { $0.chat.isRunning && $0.chat.threadID == thread } ?? false }
        // The signal fires before `state` changes, so the handler reads it on the next main-actor turn.
        lastChatState = chat.state
        chatStateToken = chat.changes.observe { [weak self] in
            DispatchQueue.main.async {
                // Only a state change counts, as with the `$state` publisher; every other chat change also fires the signal.
                guard let self, self.chat.state != self.lastChatState else { return }
                self.lastChatState = self.chat.state
                guard self.chat.state != .running, let id = self.jobToOpen else { return }
                self.jobToOpen = nil
                self.openJob(id)
            }
        }
        chat.jobFollowUp = { [weak service] thread, text in
            guard let service, let job = service.job(thread: thread), job.state.isActive else { return false }
            return (try? service.followUp(job.id, message: text)) != nil
        }
        jobs = service
        chat.syncJobs(service.jobs)
    }

    /// Spoken messages for the primary chat. It stays quiet during calls and meeting recordings, and job updates are not
    /// spoken to an empty room.
    private func makeSpokenMessages() -> SpokenMessageController {
        let controller = SpokenMessageController()
        controller.voiceKey = voiceKey
        controller.petFrame = { [weak self] in self?.activeAnchorFrame() ?? .zero }
        controller.quietReason = { [weak self] in
            guard let self else { return nil }
            if let reason = meeting.voiceQuietReason { return reason }
            let calls = callMonitor.flatMap { $0.isRunning ? $0.detector.activeApps : nil } ?? speechMic.calls()
            return calls.isEmpty ? nil : "a call"
        }
        controller.isAway = { [weak self] in
            (self?.awayPresence.idleOrZero() ?? 0) >= ConfigStore.shared.config.reminders.idleResetMinutes * 60
        }
        controller.send = { [weak self] text in self?.chatModel.sendSpoken(text) }
        controller.interruptSpeech = { [weak self] in
            guard let speech = self?.chat.speech, speech.isSpeaking else { return false }
            speech.stop()
            return true
        }
        chat.voiceModeActive = { [weak controller] in controller?.recorder.isActive ?? false }
        chat.speakHandoverReplies = { ConfigStore.shared.config.desktopControl.speakReplies }
        chat.onHandoverReply = { [weak self] text in self?.desktopAgent?.showHandoverReply(text) }
        controller.spokenTurnRunning = { [weak self] in self?.chat.readsReply ?? false }
        // The microphone stays open while the pet reads. Echo cancellation keeps its voice out. A loud, steady sound from the
        // user pauses the reading. It continues when the sound holds no real word, and a real word stops it with the sentences
        // still queued.
        controller.recorder.isSpeaking = { [weak self] in self?.chat.speech.isSpeaking ?? false }
        controller.recorder.stopSpeech = { [weak self] in self?.chat.speech.stop() }
        controller.recorder.voiceGate = voiceGate
        controller.recorder.onGateDecision = { [weak self] in self?.voiceGateLog.record($0) }
        controller.recorder.pauseSpeech = { [weak self] in (self?.chat.speech as? SpeechPlayer)?.pause() }
        controller.recorder.resumeSpeech = { [weak self] in (self?.chat.speech as? SpeechPlayer)?.resume() }
        chat.onSpokenTurnEnded = { [weak controller] failed in controller?.turnEnded(failed: failed) }
        spokenSpeechToken = chat.speech.changes.observe { [weak controller] in
            DispatchQueue.main.async { MainActor.assumeIsolated { controller?.speechChanged() } }
        }
        controller.chatVisible = { [weak self] in self?.agentOneChatVisible ?? false }
        controller.recorder.onFailure = { [weak self] message in
            guard let self else { return }
            if SpokenMessageController.failsInChat(chatVisible: agentOneChatVisible) { return chatModel.spokenFailed(message) }
            announcer.automation(AutomationNotice(id: "voice-message", symbol: "mic.slash.fill", tint: .warn, title: "Voice",
                                                        body: message, expires: 15))
        }
        controller.onStateChange = { [weak self, weak controller] in
            self?.pet.refreshMood()
            let active = controller?.recorder.isActive ?? false
            self?.chatModel?.spokenActive = active
            self?.chatModel?.spokenInChat = active && (self?.agentOneChatVisible ?? false)
        }
        let wake = WakeWordController.shared
        wake.attach(to: controller, quietReason: { [weak controller] in controller?.quietReason() },
                    desktopModeOn: { [weak self] in self?.desktopAgent?.isModeOn == true })
        wake.onDesktopWake = { [weak self] firstRequest in self?.desktopAgent?.wake(firstRequest: firstRequest) ?? false }
        wake.onBackToWaiting = { [weak self] in
            let name = ConfigStore.shared.config.pet.name
            self?.announcer.automation(AutomationNotice(id: "voice-wake-word", symbol: "ear.fill", tint: .info,
                                                        title: "Waiting", body: "Say \"Hey \(name)\" to talk again.", expires: 5))
        }
        return controller
    }

    /// Opens or closes the microphone that waits for "Hey <pet name>" or "Hey <companion>", to follow `voiceMode.wakeWord` and
    /// `desktopControl.wakeWord`.
    private func syncWakeWord() {
        _ = spokenMessages
        WakeWordController.shared.apply(config.config)
    }

    /// What the `jobs_*`, `status_*`, `memory_*` and `projects_resolve` tools read.
    private func makeAssistantContext() -> AssistantContext {
        let context = AssistantContext()
        context.jobs = { [weak self] in self?.jobs }
        context.sessions = { [weak self] in self?.store.ordered.filter { $0.source != .job } ?? [] }
        context.resolveAgent = { [weak self] id in try AgentOwner.resolve(id, registry: self?.api?.agentRecords?.registry) }
        context.alerts = { [weak self] in self?.signals.signals ?? [] }
        context.brief = { [weak self] kind in self?.brief?.brief(BriefRequest(kind: kind)) }
        context.meetings = { [weak self] in
            guard let self else { return [] }
            if meetings.meetings.isEmpty { meetings.reload() }
            return meetings.meetings
        }
        context.projects = { [weak self] in
            guard let self else { return [] }
            let front = NSWorkspace.shared.frontmostApplication
            let app = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? previousApp : front
            // Only Cursor's window: iTerm's folder needs an Apple Event, which could block here and prompt mid tool call.
            // A terminal agent's folder comes in through its session instead.
            let frontmost = app?.bundleIdentifier == SourceJumper.cursorBundleID ? WorkspaceDetector.workspace(of: app) : nil
            let sessions = store.sessions.values.sorted { $0.updatedAt > $1.updatedAt }.compactMap { $0.origin.workspace }
            return ProjectResolver.candidates(frontmost: frontmost, chat: chat.workspace, cursor: WorkspaceDetector.cursorOpenFolders(),
                                              sessions: sessions.map { URL(fileURLWithPath: $0) }, recents: chat.recents,
                                              scratch: ChatSession.scratchWorkspace)
        }
        context.openJob = { [weak self] id in
            guard let self else { return .failure(JobError(message: "ironpet is quitting")) }
            // Opening a thread replaces the chat's, which would end the turn that asked, so it waits for that turn.
            guard chat.isRunning else {
                openJob(id)
                return .success("Opened the job's thread in the chat.")
            }
            jobToOpen = id
            return .success("The job's thread opens in the chat when this reply ends.")
        }
        return context
    }

    /// Opens a job's thread in the chat, and shows its waiting approvals again. A job with no thread yet opens the Agents section.
    func openJob(_ id: String) {
        guard let jobs, let job = jobs.job(id) else { return pet.showWindow(.agents) }
        jobs.showApprovals(id)
        guard let thread = job.thread.flatMap(ThreadStore.header) else { return pet.showWindow(.agents) }
        chat.open(thread)
        showChat()
    }

    /// The morning brief and the recap: built from the stores for `digest` automations. The bubble's entry in Notifications holds
    /// the full text.
    private func setUpBrief(_ service: AutomationService, tasks: TaskStore) {
        let source = api.today
        source.activity = activity
        source.now = { [weak self] in Date().addingTimeInterval(self?.testClockOffset ?? 0) }
        brief = source
        pet.review = api.review
        pet.needsYou = api.needsYou
        service.digest = { kind, a, slot in source.brief(BriefRequest(kind: kind, weekdays: kind == .brief ? a.trigger.weekdays : nil, day: slot)) }
        service.showDigest = { [weak self] brief, a, _ in self?.announcer.brief(brief, automation: a) }
    }

    /// Builds Ghost's memory on the shared database: the entity store, the one-time move of the old note files onto pages, the background
    /// indexing of saved chats and meetings, and the hourly digest that learns from them.
    private func setUpMemory(_ database: Database) {
        let store = EntityMemoryStore(database: database)
        EntityMemoryStore.shared = store
        MemoryMigration.run(into: store)
        let index = store.index
        ThreadStore.didSave = { [index] thread, removed in index.indexThread(thread, removed: removed) }
        store.index.backfill(threads: { ThreadStore.recent(limit: .max, automationLimit: 0, items: true) }, meetings: Paths.meetings)
        let reflector = MemoryReflector(store: store, index: store.index, spawner: platform.processes)
        reflector.automatic = !TestControl.isEnabled
        reflector.runsJobs = jobGate
        reflector.remoteCaptures = { ReflectionReading.remoteCaptures(database) }
        reflector.onChange = { [weak self] in self?.settingsModel.memory?.reload() }
        reflector.seedIfNeeded()
        reflector.captures = { [weak self] in self?.capture?.store.recent(limit: 200) ?? [] }
        reflector.digestAgent = { [weak self] in self?.chat.agent.id }
        // A name that stays ambiguous is asked once, not again with a notification every digest.
        reflector.post = { [weak self] signal in
            guard let self else { return }
            signals.add(signal, notify: !signals.signals.contains { $0.id == signal.id })
        }
        memory = reflector
        api.memory?.cleanupClassifier = { [weak reflector] in
            guard let reflector, let agent = reflector.digestReaderAgent() else { return nil }
            return reflector.cleanupClassifier(agent: agent)
        }
        api.memory?.lastPassError = { [weak reflector] in reflector?.lastError }
        let memorySettings = MemorySettingsModel(api: api.memory ?? MemoryAPI(services: { nil }), reflector: reflector)
        memorySettings.spawner = platform.processes
        settingsModel.memory = memorySettings
        // Every minute the digest checks whether `memory.digestMinutes` have passed. A minute after launch it runs once, so the agents are
        // not started while the app is still coming up. An automated run reads only what it sends.
        startJob(BackgroundJobs.memoryReflector) { [weak reflector, weak self] in
            reflector?.tick(); self?.runWritingStyleLearningIfDue()
        }
        if !TestControl.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak reflector] in reflector?.tick() }
        }
    }

    /// The daily journal: an hourly pass over what ironpet already keeps. It reads the capture store, the meeting folders, the activity log,
    /// the resolved inbox items and the saved chats, and sends them only to the active agent, restricted, on its cheap model for the hourly
    /// update and its default model for the end-of-day entry.
    private func setUpJournal(_ database: Database) {
        let store = JournalStore(database: database)
        meetings.loadIfNeeded()
        var sources = JournalSources()
        sources.captures = { [weak self] range in self?.capture?.store.captures(in: range) ?? [] }
        sources.captureEnabled = { ConfigStore.shared.config.screenCapture.enabled }
        sources.excludedApps = { ConfigStore.shared.config.screenCapture.excludedApps }
        // Time per project from the active-time ledger, which already leaves out paused, locked, excluded and private-window time.
        sources.ledger = { [weak self] range in
            guard ConfigStore.shared.config.screenCapture.enabled, let ledger = self?.capture?.ledger else { return [] }
            let report = ledger.report(since: range.start, until: range.end, groupBy: .project, rules: ConfigStore.shared.config.review.projectRules)
            return report.groups.prefix(8).filter { $0.minutes > 0 }.map { JournalTime(name: $0.name, minutes: $0.minutes) }
        }
        sources.meetings = { [weak self] range in
            (self?.meetings.meetings ?? []).filter { range.contains($0.date) }.map { record in
                let text = record.hasSummary ? (try? String(contentsOf: record.summaryURL, encoding: .utf8)) ?? record.preview : record.preview
                return JournalMeeting(id: record.id, start: record.date, title: record.title, summary: text)
            }
        }
        sources.events = { [weak self] range in
            self?.activity?.events(in: range, kinds: [.sessionDone, .sessionFailed, .automationBubble, .taskSuggested, .taskDone]) ?? []
        }
        sources.resolvedTasks = { [weak self] range in
            (self?.taskStore?.resolved(limit: 200) ?? []).filter { range.contains($0.resolved) }
                .map { JournalTaskLine(title: $0.title, at: $0.resolved, detail: $0.reason) }
        }
        sources.chat = { range in
            ThreadStore.recent(limit: 50, automationLimit: 0, localOnly: true, items: true).filter { !$0.isAutomationRun && $0.job == nil }.flatMap { thread in
                thread.items.compactMap { item -> JournalChatLine? in
                    guard case .user(let text) = item.kind, item.origin != ChatSession.automationOrigin, let at = item.date, range.contains(at) else { return nil }
                    return JournalChatLine(at: at, text: text)
                }
            }
        }
        let service = JournalService(store: store, sources: sources) { [weak self] prompt, tier in
            guard let self else { return .failure(ReflectionError("ironpet is closing")) }
            return await runJournal(prompt, tier: tier)
        }
        service.automatic = !TestControl.isEnabled
        service.runsJobs = jobGate
        journal = service
        let journalAPI = JournalAPI(store: store, service: service)
        api.attach(journal: journalAPI)
        api.appIcons = { bundleId in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return nil }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            let size = NSSize(width: 64, height: 64)
            let image = NSImage(size: size)
            image.lockFocus()
            icon.draw(in: NSRect(origin: .zero, size: size))
            image.unlockFocus()
            guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
            return rep.representation(using: .png, properties: [:])
        }
        api.attach(onboardingHost: onboardingHost)
        pet.journal = JournalTimelineModel(api: journalAPI)
        settingsModel.journal = journalAPI
        pet.onJournalSummary = { [weak self] text in self?.sendToChat(text, show: true, title: "Journal", busyBody: "Send the summary request to the chat?") }
        // A minute after launch it checks once, so the agent is not started while the app is still coming up.
        startJob(BackgroundJobs.journal) { [weak service] in
            service?.tick()
        }
        if !TestControl.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak service] in service?.tick() }
        }
    }

    /// The active agent writes the entry: a tool-less turn, on its cheap model for the hourly update.
    private func runJournal(_ prompt: String, tier: JournalService.Tier) async -> Result<String, ReflectionError> {
        let agent = api.chats.activeAgentID
        let kind = api.agentRecords?.registry.list().first { $0.id == agent }?.agentCli ?? chat.agent.id
        let reader = ReflectionReader(agent: kind, model: tier == .cheap ? Config.Memory.cheapModels[kind] : nil)
        return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: platform.processes, scratch: "journal", feature: .journal,
                                         refusal: "\(PetName.current)'s journal only answers", settings: "Agents", timeout: 180)
    }

    /// The Inbox scan: every `tasks.inboxScanMinutes` it reads the new chat messages and, when asked, the new screen text, and files what the
    /// user committed to. It reads nothing while `tasks.inboxScan` is off.
    private func setUpInboxScan(_ database: Database, tasks: TaskStore) {
        let scanner = InboxScanner(store: tasks, spawner: platform.processes)
        scanner.automatic = !TestControl.isEnabled
        scanner.runsJobs = jobGate
        scanner.remoteCaptures = { ReflectionReading.remoteCaptures(database) }
        scanner.config = { [config] in config.config.tasks }
        scanner.captures = { [weak self] in self?.capture?.store.recent(limit: 200) ?? [] }
        scanner.digestAgent = { [weak self] in self?.chat.agent.id }
        scanner.added = { [weak self] added, job in
            guard let self else { return }
            // A meeting's items follow the meeting's bubble switch, the others the scan's.
            offerSuggestions(added, bubble: job.isMeeting ? config.config.tasks.meetingSuggestionBubbles : config.config.tasks.inboxScanBubbles)
        }
        scanner.seedIfNeeded()
        inboxScanner = scanner
        startJob(BackgroundJobs.inboxScan) { [weak scanner] in
            scanner?.tick()
        }
        if !TestControl.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak scanner] in scanner?.tick() }
        }
    }

    /// The inbox review: every `tasks.inboxReviewMinutes` an agent checks the open items at their source, and ironpet resolves, notes and
    /// merges from its answer. Nothing runs while `tasks.inboxReview` is off, except "Review all now".
    private func setUpInboxReview(_ database: Database, tasks: TaskStore) {
        let reviewer = InboxReviewer(store: tasks, reviews: ReviewStore(database: database), spawner: platform.processes)
        reviewer.automatic = !TestControl.isEnabled
        reviewer.runsJobs = jobGate
        reviewer.config = { [config] in config.config.tasks }
        reviewer.agent = { [weak self] in self?.chat.agent.id }
        reviewer.facts = { [weak self] in
            let jobs = (self?.jobs?.jobs ?? []).prefix(30).map { "job \($0.id): \($0.title) (\($0.state.rawValue))" }
            let automations = (self?.automations?.store.automations ?? []).prefix(30).map { "automation \($0.id): \($0.name) (\($0.enabled ? "on" : "off"))" }
            return jobs + automations
        }
        // A report, not a question: it shows in the chat and starts no turn.
        reviewer.post = { [weak self] text in
            self?.chat.postSystemNotice(kind: "inbox-review", text: text, title: "Inbox review", triggersTurn: false)
        }
        inboxReviewer = reviewer
        settingsModel.reviewInboxNow = { [weak reviewer] in reviewer?.reviewAllNow() }
        startJob(BackgroundJobs.inboxReview) { [weak reviewer] in
            reviewer?.tick()
        }
        if !TestControl.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 150) { [weak reviewer] in reviewer?.tick() }
        }
    }

    /// The weekly review: the built-in automation, the gate that keeps it off empty data, the report's storage and the inbox flow.
    private func setUpReview(_ database: Database, tasks: TaskStore, service: AutomationService) {
        let store = ReviewStore(database: database)
        let job = ReviewJob(store: store, tasks: tasks, ledger: { [weak self] in self?.capture?.ledger },
                            captureEnabled: { ConfigStore.shared.config.screenCapture.enabled })
        let review = api.review
        review.ledger = capture?.ledger
        review.captureEnabled = { ConfigStore.shared.config.screenCapture.enabled }
        review.loadReviews = { store.reviews() }
        review.reasonSource = { job.unavailableReason }
        review.suggestions = { tasks.suggestions }
        review.projectRules = { ConfigStore.shared.config.review.projectRules }
        // The press is the user's go-ahead to start the chat. The prompt tells the agent to ask before it creates anything.
        review.startChat = { [weak self] prompt, title in
            self?.sendToChat(prompt, show: true, title: "Automate: " + title, busyBody: "Send this routine to the chat?")
        }
        service.runGate = { automation in automation.id == ReviewAPI.automationID ? job.gate() : .run }
        service.transformAnswer = { [weak review] automation, answer in
            guard automation.id == ReviewAPI.automationID else { return answer }
            defer { review?.changes.send() }
            return job.process(answer)
        }
        syncReview = {
            let current = ConfigStore.shared.config
            ReviewJob.sync(service.store, config: current.review, captureOn: current.screenCapture.enabled)
            store.prune(olderThanDays: current.screenCapture.retentionDays)
        }
        syncReview?()
    }

    /// A summary was written or regenerated. `agent` wrote it; nil is the summary agent in Settings, which regeneration uses.
    private func memorySawMeeting(_ folder: URL, agent: String?) {
        EntityMemoryStore.shared.index.indexMeeting(folder)
        let writer = agent ?? config.config.meetings.summaryAgent
        memory?.meetingSummaryWritten(folder, agent: writer)
    }

    /// A speaker was named or renamed in a meeting. Ensures their `person` page in Memory, refreshes the search index,
    /// and re-queues the meeting summary for reflection when `memory.learnFromMeetings` is on.
    private func memorySpeakerNamed(_ name: String, in folder: URL, agent: String?) {
        let writer = agent ?? config.config.meetings.summaryAgent
        if let memory {
            memory.speakerNamed(name, in: folder, agent: writer)
        } else {
            _ = EntityMemoryStore.shared.noteMention(EntityMemoryStore.SeenEntity(name: name, type: .person),
                                                     source: "meeting:" + folder.lastPathComponent)
            EntityMemoryStore.shared.index.indexMeeting(folder)
        }
    }

    private func memorySawAutomation(_ id: String, answer: String, agent: String) {
        let automation = automations?.store.automations.first { $0.id == id }
        memory?.automationFinished(id: id, name: automation?.name ?? id, answer: answer, agent: agent, quiet: automation?.action.quietReplies ?? [])
    }

    /// Registers this app as the local client, or refreshes its capabilities. They are the platform's real adapters, plus the desktop tools
    /// once those exist. Screen capture and desktop control start after launch, so this runs again when each one attaches.
    private func registerLocalClient() {
        clients.registerLocal(name: Host.current().localizedName ?? "This Mac", kind: .mac, platform: platform,
                              extra: desktop == nil ? [] : [.desktop])
    }

    /// Builds screen capture on the shared database and applies the switch. With the switch off nothing starts.
    private func setUpScreenCapture(_ database: Database) {
        let captureStore = CaptureStore(database: database)
        CaptureStore.restrictPermissions(of: database)
        var dependencies = CaptureService.Dependencies()
        // An automated run must not raise the macOS Accessibility prompt or read the real screen.
        if TestControl.isEnabled {
            dependencies.requestAccessibility = { false }
            dependencies.requestScreenRecording = { false }
            dependencies.makeSource = { IdleCaptureSource() }
        }
        let service = CaptureService(store: captureStore, config: { ConfigStore.shared.config.screenCapture }, dependencies: dependencies)
        service.projectRules = { ConfigStore.shared.config.review.projectRules }
        capture = service
        platform.capture = service
        api.attach(capture: platform.capture)
        registerLocalClient()
        settingsModel.capture = api.screen
        service.refreshModel()
        service.apply()
    }

    /// Builds the desktop tools on the capture privacy rules. They do nothing until the user turns Desktop control on.
    private func setUpDesktopControl() {
        // Dashboard pictures do not need screen capture, so this goes before the guard below.
        let dashboardsAPI = api.dashboards
        api.dashboards.pictureRenderer = { [weak dashboardsAPI] request in
            guard let dashboardsAPI else { throw APIError.invalid("dashboards are not available right now") }
            return try await DashboardPictureRenderer.render(request, dashboards: dashboardsAPI)
        }
        guard let capture else { return }
        let approvals = DesktopApprovals(present: { [weak self] request, decide in
            self?.announcer.automation(Self.desktopApprovalNotice(request, decide: decide))
        }, dismiss: { [weak self] request in self?.announcer.bubbles.dismiss(Self.desktopApprovalID(request)) })
        desktopApprovals = approvals
        var dependencies = DesktopService.Dependencies(privacy: capture.privacy)
        dependencies.ax = LiveDesktopAX()
        dependencies.opener = LiveDesktopOpener()
        dependencies.capturer = LiveDesktopCapturer()
        dependencies.clipboard = LiveDesktopClipboard()
        dependencies.recorder = LiveDesktopRecorder()
        // Pictures an earlier run left in the temporary folder go now.
        dependencies.captureFiles.sweepLeftovers()
        // An automated run must not read or operate the real screen. The bench copy, which has a key file, does.
        if BenchDesktopRoutes.usesIdleDesktop(testMode: TestControl.isEnabled, benchKeyLoaded: benchKeyLoaded) {
            dependencies.ax = IdleDesktopAX()
            dependencies.opener = IdleDesktopOpener()
            dependencies.capturer = IdleDesktopCapturer()
            dependencies.recorder = IdleDesktopRecorder()
            dependencies.clipboard = IdleDesktopClipboard()
        }
        dependencies.enabled = { ConfigStore.shared.config.desktopControl.enabled }
        // A posted click lands on the top window at its point, so the helper's card must never be the target. The service asks from
        // its own queue, and the card is read on the main thread.
        dependencies.ownPanels = { [weak self] in
            let read: () -> [DesktopRect] = { MainActor.assumeIsolated { self?.desktopAgent?.cardArea() ?? [] } }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        // Which ironpet windows cover the screen and which let it through, and hiding a covering one before a click under it. The
        // service asks from its own queue; windows are read and hidden on the main thread.
        dependencies.ownWindows = {
            let read: () -> [DesktopOwnWindow] = { MainActor.assumeIsolated { OwnWindowRegistry.shared.windows() } }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
        dependencies.hideOwnWindow = { number in
            let hide: () -> Void = { MainActor.assumeIsolated { _ = OwnWindowRegistry.shared.hide(number: number) } }
            if Thread.isMainThread { hide() } else { DispatchQueue.main.sync(execute: hide) }
        }
        // The service posts from its own queue. The flame follows each point in order on the main thread.
        dependencies.pointerMoved = { [weak self] point in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.desktopAgent?.pointerMoved(point) } }
        }
        dependencies.approve = { request in await approvals.ask(request) }
        dependencies.record = { [weak self] record in
            DispatchQueue.main.async { self?.activity?.record(.desktopAction(record)) }
        }
        let service = DesktopService(dependencies)
        desktop = service
        setUpDesktopAgent(dependencies)
        api.attach(desktop: service)
        api.desktop?.runTask = { [weak self] task in await self?.desktopAgent?.runForChat(task) }
        api.desktop?.closeHelper = { [weak self] reason in self?.desktopAgent?.closeHelper(reason) ?? false }
        api.desktop?.modeOn = { [weak self] in self?.desktopAgent?.isModeOn == true }
        api.desktop?.isAskingMain = { [weak self] in self?.desktopAgent?.isAskingMain ?? false }
        api.desktop?.isLocked = { WakeWordController.screenLocked() }
        api.desktop?.activity = desktopAgent?.agent.activity
        desktopAgent?.agent.voiceGate = voiceGate
        desktopAgent?.agent.gateLog = voiceGateLog
        api.desktop?.gateLog = voiceGateLog
        api.desktop?.triggerStore = desktopAgent?.agent.triggers
        settingsModel.desktop = api.desktop
        settingsModel.showHelperLog = { [weak self] in
            // A normal window would open behind the floating ironpet window.
            self?.pet.closeWindow()
            self?.helperLogWindow.show()
        }
        let chat = api.chat
        let origin = ChatOrigin(client: ChatOrigin.desktopClient, ref: "agent")
        desktopAgent?.connectMainAgent(
            DesktopMainAsker(send: { question in try await chat.send(SendChatRequest(text: question, origin: origin)).outcome },
                             listen: { handler in chat.onTurn { who, event in if who == origin { handler(event) } } }),
            name: { chat.agentName ?? "the main agent" })
        // A request the desktop agent hands over goes to the chat of the active agent, as a spoken message does in voice mode.
        let router = voiceRouter()
        desktopAgent?.connectHandover { request in await router.handOver(request) }
        desktopAgent?.connectHandoverName { router.targetName }
        // A spoken answer to a question the main agent asked goes to its chat. The active agent's chat is the one that is read aloud.
        desktopAgent?.connectFollowUps(
            waiting: { [weak self] in
                guard let self, let active = try? self.api.chats.api(for: self.api.chats.activeAgentID) else { return .nothing }
                let waiting = active.waiting()
                return DesktopMainWaiting.from(approvals: waiting.approvals, forms: waiting.forms)
            },
            send: { [weak self] answer in
                guard let self else { return }
                switch answer {
                case .words(let text): router.routeSpoken(text)
                case .choice(let form, let field, let value):
                    guard let active = try? self.api.chats.api(for: self.api.chats.activeAgentID) else { return }
                    Task {
                        try? await active.answerForm(AnswerFormRequest(id: form, field: field, value: .one(value)))
                        try? await active.submitForm(form)
                    }
                case .tell: break
                }
            })
        api.chats.onMoved = { [weak self] agent, move in
            guard let self, agent == self.api.chats.activeAgentID else { return }
            switch move {
            case .replyRead(let text): self.desktopAgent?.mainReplyRead(text)
            case .userSent: self.desktopAgent?.mainChatMoved()
            }
        }
        let speech = self.chat.speech
        let reading = { [weak self] in self?.api.chats.session(for: self?.api.chats.activeAgentID) }
        desktopAgent?.chatVoice = ChatVoiceLink(
            isSpeaking: { speech.isSpeaking },
            isPlaying: { (speech as? SpeechPlayer)?.isPlayingAudio ?? false },
            pause: { (speech as? SpeechPlayer)?.pause() },
            resume: { (speech as? SpeechPlayer)?.resume() },
            cutMessage: { reading()?.cutReply() },
            canSpeak: { speech.isEnabled() })
        (speech as? SpeechPlayer)?.holds = { [weak self] in self?.desktopAgent?.holdsChatVoice ?? false }
        registerLocalClient()
        settingsModel.desktopLog = { [weak self] in
            self?.activity?.events(in: DateInterval(start: Date().addingTimeInterval(-ActivityLog.retention), end: Date().addingTimeInterval(60)), kinds: [.desktopAction]).reversed() ?? []
        }
        api.desktopLog = settingsModel.desktopLog
    }

    /// The desktop agent has its own `DesktopService`, so the refs of its reads never replace the ones an MCP agent holds. Its approvals go
    /// to the pill instead of a bubble: the screen passes the question to the agent's loop, which asks there.
    /// What would turn desktop mode off now: a locked screen, a meeting recording, or the apps that hold the microphone for a call.
    /// The mode watch lets a call hold it for 4 s before the mode turns off.
    private func desktopQuiet() -> DesktopQuiet? {
        if WakeWordController.screenLocked() { return .lockedScreen }
        if [.recording, .finishing].contains(meeting.phase) { return .meeting }
        let calls = callMonitor.flatMap { $0.isRunning ? $0.detector.activeApps : nil } ?? speechMic.calls()
        return calls.isEmpty ? nil : .call(apps: calls.sorted())
    }

    /// True once the bench key file gave the helper a key (part BC, test mode only).
    private var benchKeyLoaded = false

    /// With `--test-mode` and `IRONPET_BENCH_KEY_FILE`, the helper's Anthropic key comes from that file, held in memory only: not in
    /// the Keychain, a config file, the Helper log or a frame. A file that is not a plain mode 600 file of this user is refused.
    private func loadBenchKey() {
        guard TestControl.isEnabled, let path = ProcessInfo.processInfo.environment["IRONPET_BENCH_KEY_FILE"] else { return }
        switch BenchKeyFile.read(path: path) {
        case .key(let key):
            let memory = InMemorySecretStore()
            guard memory.save(text: key, service: BuiltinAgentKeys.service, account: BuiltinAgentProvider.anthropic.rawValue) else { return }
            BuiltinAgent.keys = BuiltinAgentKeys(store: memory)
            benchKeyLoaded = true
        case .refused(let line):
            Logger(subsystem: "ironpet", category: "bench").error("\(line, privacy: .public)")
        case .missing:
            Logger(subsystem: "ironpet", category: "bench").error("Bench key file not found")
        }
    }

    /// The answer of the last `/test/desktop/act` call (test mode only).
    private var benchActResult: [String: Any] = [:]

    private func benchDesktopRoutes() -> BenchDesktopRoutes {
        var routes = BenchDesktopRoutes(enabled: TestControl.isEnabled)
        routes.hear = { [weak self] text in self?.desktopAgent?.benchHear(text) }
        routes.hearSamples = { [weak self] samples in self?.desktopAgent?.benchHearSamples(samples) ?? 0 }
        routes.postKey = { combo in BenchKeyPress.post(combo) }
        routes.movePointer = { BenchPointerMove.move(to: $0) }
        routes.calendarAccess = { ask in if ask, BenchCalendar.accessStatus() == "notDetermined" { BenchCalendar.requestAccess() }; return BenchCalendar.accessStatus() }
        routes.tree = { [weak self] app in
            // The route runs on the main thread, so the service is taken here and the read runs off it while this waits.
            guard let service = (self?.desktopAgent?.agent.screen as? ServiceDesktopScreen)?.service else { return ["ok": false, "error": "no desktop helper"] }
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var result: [String: Any] = ["ok": false, "error": "the read did not finish"]
            Task.detached {
                switch await service.readFront(app: app) {
                case .success(let read): result = ["ok": true, "app": read.app.name, "window": read.windowTitle, "elements": read.elements, "tree": BenchTreeDump.dump(read.tree)]
                case .failure(let failure): result = ["ok": false, "error": "\(failure)"]
                }
                done.signal()
            }
            _ = done.wait(timeout: .now() + 40)
            return result
        }
        routes.act = { [weak self] tool, args in
            guard let screen = self?.desktopAgent?.agent.screen as? ServiceDesktopScreen else { return ["ok": false, "error": "no desktop helper"] }
            self?.benchActResult = ["ok": false, "pending": true]
            nonisolated(unsafe) let arguments = args
            Task { @MainActor [weak self] in
                if tool == "read" {
                    self?.benchActResult = ["ok": true, "text": await screen.readTree().text]
                } else {
                    let result = await screen.perform(DesktopToolCall(name: tool, args: arguments), approved: false, ask: { _ in false })
                    self?.benchActResult = ["ok": !result.isError, "text": result.text]
                }
            }
            return ["ok": true, "started": true]
        }
        routes.endPause = { body in
            BenchEndPause.shared.start(clips: body["clips"] as? [[String: Any]] ?? [], pauses: (body["pauses"] as? [NSNumber] ?? []).map(\.doubleValue),
                                       out: body["out"] as? String ?? "")
        }
        routes.endPauseProgress = { var result = BenchEndPause.shared.progress; result["ok"] = true; return result }
        routes.actResult = { [weak self] in self?.benchActResult ?? ["ok": false, "error": "nothing started"] }
        routes.state = { [weak self] in self?.desktopAgent?.benchState() ?? [:] }
        routes.answer = { [weak self] yes in self?.desktopAgent?.benchAnswer(yes) }
        routes.stop = { [weak self] in self?.desktopAgent?.stop("bench", by: .shortcut) }
        routes.keyLoaded = { [weak self] in self?.benchKeyLoaded ?? false }
        routes.voiceModels = { start in
            let models = OnDeviceVoiceModels.shared
            if start { models.downloadAll() }
            var result: [String: Any] = ["ready": models.isReady, "engineSet": OnDeviceSpeech.shared.engine != nil]
            for kind in OnDeviceVoiceModels.Kind.required {
                switch models.state(kind) {
                case .ready: result[kind.rawValue] = "ready"
                case .notDownloaded: result[kind.rawValue] = "notDownloaded"
                case .downloading(let fraction): result[kind.rawValue] = "downloading \(Int(fraction * 100))%"
                case .failed(let message): result[kind.rawValue] = "failed: \(message)"
                }
            }
            return result
        }
        routes.log = { [weak self] in
            (self?.api?.desktop?.helperLog() ?? []).prefix(5).map { row in
                ["words": row.words, "ending": row.ending, "actions": row.actions, "steps": row.steps, "cost": row.cost ?? "", "answer": row.answer ?? ""]
            }
        }
        routes.configure = { body in
            ConfigStore.shared.update { config in
                if let dollars = (body["taskLimitDollars"] as? NSNumber)?.doubleValue {
                    config.desktopControl.taskLimit = DesktopTaskLimit(enabled: true, dollars: dollars)
                }
                if let raw = body["effortMax"] as? String, let level = DesktopEffortLevel(rawValue: raw) { config.desktopControl.agentEffortMax = level }
                if let raw = body["effort"] as? String, let level = DesktopEffortLevel(rawValue: raw) { config.desktopControl.agentEffort = level }
                config.desktopControl.agentEffort = min(config.desktopControl.agentEffort, config.desktopControl.agentEffortMax)
            }
            let control = ConfigStore.shared.config.desktopControl
            return ["taskLimitDollars": control.taskLimit.dollars, "effort": control.agentEffort.rawValue, "effortMax": control.agentEffortMax.rawValue]
        }
        return routes
    }

    private func setUpDesktopAgent(_ shared: DesktopService.Dependencies) {
        var dependencies = shared
        dependencies.approve = { _ in false }
        // The helper's pictures come from one stream that runs only while a task runs. An automated run takes none.
        // The bench copy (a test-mode run with a key file) takes real pictures: the helper has to see the fixture.
        let feed: LiveScreenFeed? = TestControl.isEnabled && !benchKeyLoaded ? nil : LiveScreenFeed()
        dependencies.screenFeed = feed
        let screen = ServiceDesktopScreen(service: DesktopService(dependencies), launcher: LiveDesktopAppLauncher())
        screen.elementListOn = { ConfigStore.shared.config.desktopControl.elementList }
        let controller = DesktopAgentController(screen: screen, keys: { BuiltinAgent.keys }, config: { ConfigStore.shared.config },
                                                saveFlameHome: { home in ConfigStore.shared.update { $0.desktopControl.flameHome = home } })
        controller.agent.clearCaptures = { [files = dependencies.captureFiles] in files.deleteAll() }
        controller.screenFeed = feed
        controller.agent.taskStarted = { [weak feed] in feed?.taskStarted() }
        controller.agent.taskEnded = { [weak feed] in feed?.taskEnded() }
        // A spot saved or reset in Settings moves the flame at once.
        changeTokens.append(ConfigStore.shared.changes.observe { [weak controller] in
            DispatchQueue.main.async { controller?.syncHome() }
        })
        controller.voiceKey = voiceKey
        controller.agent.triggers = DesktopTriggerRules(file: Paths.root.appendingPathComponent("desktop-triggers.json"))
        controller.petFrame = { [weak self] in self?.activeAnchorFrame() ?? .zero }
        controller.openSettings = { [weak self] in self?.showSettings(tab: "desktop") }
        controller.quietReason = { [weak self] in
            if WakeWordController.screenLocked() { return "a locked screen" }
            return self?.spokenMessages.quietReason()
        }
        controller.voiceModeActive = { [weak self] in self?.spokenMessages.recorder.isActive == true }
        controller.desktopQuiet = { [weak self] in self?.desktopQuiet() }
        // Whichever of voice mode and desktop mode starts second ends the other, so they never both hold the microphone.
        let arbiter = MicArbiter { [weak self, weak controller] owner in
            switch owner {
            case .voice: self?.spokenMessages.recorder.cancel()
            case .desktop: controller?.turnModeOff(.voiceModeStarted)
            }
        }
        controller.onModeChange = { [weak self] on in
            // Desktop mode holds the microphone: the wake phrase listener hands it over, and gives it back when the mode ends.
            let plan = DesktopMotionPlan.make(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            if on {
                arbiter.acquire(.desktop)
                self?.spokenMessages.conversationStarted()
                if plan.squashesPet { self?.pet.squash() }
            } else {
                arbiter.release(.desktop)
                self?.spokenMessages.conversationEnded()
                // The avatar spins back into the pet, and the pet squashes as it arrives.
                if plan.squashesPet {
                    DispatchQueue.main.asyncAfter(deadline: .now() + plan.disappearSeconds - 0.25) { self?.pet.squash() }
                }
            }
            self?.refreshMenuBarState()
        }
        controller.onStateChange = { [weak self] in self?.pet.refreshMood() }
        spokenMessages.willStart = { arbiter.acquire(.voice) }
        controller.onPresence = { [weak self] presence in self?.pet.setDesktopPresence(presence) }
        if DesktopAgentController.debugEntryEnabled { controller.installDebugEntry() }
        desktopAgent = controller
        announcer.desktopModeOn = { [weak self] in self?.desktopAgent?.isModeOn == true }
        controller.warmLive()
    }

    /// Offers the tools of the paired Macs and of the devices (phones and desktop apps) with an open tool channel to this Mac's agent. A call that needs approval
    /// shows the desktop approval bubble with "Runs on: <device>".
    private func setUpDeviceTools() {
        let tools = DeviceTools(asker: { ThreadStore.localNode }, approver: { [weak self] title, detail, runsOn in
            await self?.desktopApprovals?.ask(DesktopApproval(title: title, detail: detail, runsOn: runsOn)) ?? false
        }, paired: { [weak self] in
            // Every paired device, connected or not, so a tool prefix never depends on who connects first.
            guard let self, let api = self.api else { return [] }
            // A paired Mac is listed once, as its peer, so its inbound device row is left out.
            var all = (self.remote?.service.store.devices() ?? []).filter { $0.kind != .mac }.map { (id: $0.id, name: $0.name) }
            if let clients = api.syncClients { all += clients.peers.all().filter { $0.kind == .mac }.map { (id: $0.nodeID, name: $0.name) } }
            return all
        }, targets: { [weak self] in
            guard let self, let api = self.api else { return [] }
            var targets: [DeviceToolTarget] = []
            if let clients = api.syncClients {
                for peer in clients.peers.all() where peer.kind == .mac {
                    guard let client = clients.client(for: peer.nodeID) else { continue }
                    targets.append(DeviceToolTarget(id: peer.nodeID, name: peer.name, remote: MacDeviceRemote(client: client, pairedName: peer.name)))
                }
            }
            if let channels = self.remote?.server?.toolChannels {
                for device in channels.reachable {
                    targets.append(DeviceToolTarget(id: device.id, name: device.name, remote: ChannelDeviceRemote(channels: channels, device: device)))
                }
            }
            return targets
        })
        deviceTools = tools
        ChatSession.deviceRanNode = { [weak tools] name in tools?.ranNode(forToolNamed: name) }
        ChatSession.deviceRanName = { [weak tools] name in tools?.ranName(forToolNamed: name) }
    }

    /// The approval bubble for an action an agent wants to take. An action that runs on another device says "Runs on: <device>".
    static func desktopApprovalNotice(_ request: DesktopApproval, decide: @escaping (Bool) -> Void) -> AutomationNotice {
        BubbleBuilders.desktopApprovalNotice(request, decide: decide)
    }

    private static func desktopApprovalID(_ request: DesktopApproval) -> String { BubbleBuilders.desktopApprovalID(request) }

    @objc private func showScreenSection() { pet.showWindow(.screen) }

    @objc private func captureMenuAction(_ sender: NSMenuItem) {
        guard let capture else { return }
        switch sender.representedObject as? String {
        case "pause15": capture.privacy.pause(for: 15 * 60)
        case "pause60": capture.privacy.pause(for: 3600)
        case "pauseTomorrow": capture.privacy.pauseUntilTomorrow()
        case "resume": capture.privacy.resume()
        default: break
        }
        capture.refreshModel()
    }

    /// The pause controls, shown only while screen capture is on.
    private func captureMenuItem() -> NSMenuItem? {
        guard let capture, config.config.screenCapture.enabled else { return nil }
        let submenu = NSMenu()
        func add(_ title: String, _ key: String, on: Bool = false) {
            let item = NSMenuItem(title: title, action: #selector(captureMenuAction(_:)), keyEquivalent: "")
            item.representedObject = key
            item.target = self
            item.state = on ? .on : .off
            submenu.addItem(item)
        }
        if capture.privacy.isPaused() {
            add("Resume capture", "resume")
        } else {
            add("Pause for 15 minutes", "pause15")
            add("Pause for 1 hour", "pause60")
            add("Pause until tomorrow", "pauseTomorrow")
        }
        submenu.addItem(.separator())
        let captures = NSMenuItem(title: "Show captures…", action: #selector(showScreenSection), keyEquivalent: "")
        captures.target = self
        submenu.addItem(captures)
        let settings = NSMenuItem(title: "Screen settings…", action: #selector(showScreenSettings), keyEquivalent: "")
        settings.target = self
        submenu.addItem(settings)
        let state = capture.privacy.isPaused() ? "paused" : "on"
        let item = NSMenuItem(title: "Screen capture (\(state))", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// With the switch on, installs and updates the skills for the agents found on this Mac and says so in one bubble. With it off, offers instead.
    private func checkSkills() {
        let manager = SkillManager.standard
        if config.config.skills.autoUpdate { manager.updateInstalled() }
        NotificationCenter.default.post(name: .skillsChanged, object: nil)
        guard onboardingWindow == nil else { return }
        let pending = SkillPrompt.pending(manager.entries(), dismissed: SkillPrompt.dismissed())
        guard !pending.isEmpty else { return }
        // The switch in Settings → Skills also covers skills that are not installed yet, for the agents found on this Mac.
        if config.config.skills.autoUpdate {
            installSkills(pending)
            return
        }
        let message = SkillPrompt.message(pending)
        announcer.automation(AutomationNotice(
            id: "skill-install", symbol: "sparkles", tint: .info, title: message.title, body: message.body,
            buttons: [.init(title: message.button, primary: true) { [weak self] in self?.installSkills(pending) },
                      .init(title: "Not now") { SkillPrompt.dismiss(pending) }]))
    }

    private func installSkills(_ pending: [SkillManager.Entry]) {
        defer { NotificationCenter.default.post(name: .skillsChanged, object: nil) }
        do {
            let results = try SkillManager.standard.install(names: pending.map(\.skill.name))
            let outcomes = results.flatMap { $0.outcomes }
            let problems = outcomes.filter { $0.result == "failed" || $0.result == "skipped" }
            let linked = outcomes.filter { $0.result == "linked" || $0.result == "copied" }
            let agents = Set(linked.map { $0.agent.name }).sorted()
            var body = "Installed in ~/.agents/skills."
            if !problems.isEmpty { body = SkillInstaller.describe(problems) }
            else if !agents.isEmpty { body = "Installed for " + agents.joined(separator: ", ") + "." }
            announcer.automation(AutomationNotice(
                id: "skill-install", symbol: problems.isEmpty ? "checkmark.seal.fill" : SharedSymbols.warning,
                tint: problems.isEmpty ? .good : .warn, title: problems.isEmpty ? "Skills installed" : "Skills installed with problems",
                body: body, expires: 15))
        } catch {
            announcer.automation(AutomationNotice(id: "skill-install", symbol: SharedSymbols.warning, tint: .bad,
                                                  title: "Could not install the skills", body: error.localizedDescription, expires: 20))
        }
    }

    /// What the `memory_*` tools work on. The chat that is running names the note's source and the default project.
    private var memoryServices: MemoryMCP.Services? {
        guard memory != nil else { return nil }
        let store = EntityMemoryStore.shared
        return MemoryMCP.Services(store: store, index: store.index, screen: capture?.store,
                                  context: { [weak self] in (self?.chat.threadID, self?.chat.workspace) },
                                  jobFolder: { [weak self] id in self?.jobs?.job(id).map { URL(fileURLWithPath: $0.folder) } })
    }

    /// The tools Ghost's chat agents get: ironpet's automations, tasks, screen captures and memory, over a stdio bridge to the loopback server.
    private func registerMCPServer() {
        guard let executable = Bundle.main.executablePath else { return }
        let servers = MCPEndpoint.defaultServers(executable: executable, isolatedRoot: Paths.isIsolated ? Paths.root.path : nil)
        // Composio's tools come through this entry too: the server lists them and passes their calls on with the credential it holds,
        // so no session is given the credential.
        ACPBackend.defaultMCPServers = { servers }
        Task { [composio] in
            await composio.loadCredential()
            composio.scheduleRenewal()
        }
    }

    /// Applies settings that need more than being read at the point of use.
    /// The stop and wait lists of a config, cleaned the way the Settings field cleans them.
    private static func interruptWords(in config: Config) -> DesktopInterruptWords.Lists {
        DesktopInterruptWords.resolve(stopEntries: config.desktopControl.stopWords, waitEntries: config.desktopControl.waitWords).lists
    }

    private func apply(config new: Config, previous old: Config) {
        updates.apply(new.updates)
        let words = Self.interruptWords(in: new)
        if let line = DesktopInterruptWords.changeLine(from: DesktopInterruptWords.current, to: words) { desktopAgent?.writeHelperLog(line) }
        DesktopInterruptWords.current = words
        let (newAgents, oldAgents) = (hookAgents(in: new), hookAgents(in: old))
        setHooks(installed: newAgents.filter { !oldAgents.contains($0) })
        setHooks(removed: oldAgents.filter { !newAgents.contains($0) })
        if old.integrations.trackAgents, !new.integrations.trackAgents {
            // Tracking off leaves nothing of ironpet in any agent's config, including hooks an older version left behind.
            setHooks(removed: HookInstaller.Agent.allCases.filter { installer.isInstalled($0) })
        }
        pet.setAgentsTracked(new.integrations.trackAgents)
        if new.review != old.review || new.screenCapture.enabled != old.screenCapture.enabled { syncReview?() }
        if new.window.keepOnTop != old.window.keepOnTop { syncPetsOnTop(new.window.keepOnTop) }
        if new.window.petSize != old.window.petSize {
            pet.applySize()
            agentPets?.pets.values.forEach { $0.controller.applySize() }
        }
        if new.window.showPet != old.window.showPet { applyPetVisibility(new.window.showPet, initial: false) }
        syncMenuShortcuts()
        // Voice off ends a recording, not a task the chat started with `desktop_do`, which needs no voice.
        // Either setting off ends desktop mode, which holds the microphone, so nothing listens with its shortcut gone.
        if !new.desktopControl.enabled || !new.voice.enabled { desktopAgent?.turnModeOff(.settings) }
        if !new.desktopControl.enabled { desktopAgent?.stop("settings") } else if !new.voice.enabled { desktopAgent?.cancelRecording() }
        if new.telegram.enabled != old.telegram.enabled { telegram.setEnabled(new.telegram.enabled) }
        if !new.voice.enabled { chatModel.voice.cancel(); dictation.cancel(); spokenMessages.recorder.cancel() }
        if !new.meetings.enabled { meeting.dismiss() }
        startCallMonitor()
        syncRoomSuggestions()
        syncSpeechQuiet()
        syncWakeWord()
        if new.pet.sprite != old.pet.sprite {
            pet.reloadAtlas()
            dockIcon.update(sprite: new.pet.sprite)
            refreshMenuBarState()
        } else if new.pet.name != old.pet.name {
            refreshMenuBarState()
        }
        if new.screenCapture != old.screenCapture { capture?.apply(new.screenCapture) }
    }

    /// `window.keepOnTop` applies to every pet and to the bubbles beside them; menu bar bubbles always float.
    private func syncPetsOnTop(_ keepOnTop: Bool) {
        pet.syncKeepOnTop()
        agentPets?.pets.values.forEach { $0.controller.syncKeepOnTop() }
        bubblePanel.setKeepOnTop(config.config.window.showPet ? keepOnTop : true)
    }

    /// The global shortcuts and what each one does. Registered by `registerHotKeys`, again on every change to them.
    private lazy var globalHotKeys: GlobalHotKeys = {
        let keys = GlobalHotKeys(settings: api.settings, entries: [
            .init(name: "chat", hotKeyID: 1, text: { $0.hotkeys.chat.isEmpty ? nil : $0.hotkeys.chat }, handler: { [weak self] in self?.toggleChat() }),
            .init(name: "captureWindow", hotKeyID: 2, text: { $0.hotkeys.captureWindow.isEmpty ? nil : $0.hotkeys.captureWindow },
                  handler: { [weak self] in self?.captureScreen(region: false) }),
            .init(name: "captureRegion", hotKeyID: 3, text: { $0.hotkeys.captureRegion.isEmpty ? nil : $0.hotkeys.captureRegion },
                  handler: { [weak self] in self?.captureScreen(region: true) }),
            .init(name: "copyVersion", hotKeyID: 12, text: { $0.hotkeys.copyVersion.isEmpty ? nil : $0.hotkeys.copyVersion },
                  handler: { [weak self] in self?.copyVersion(nil) }),
            .init(name: "replyDraft", hotKeyID: 14, text: { $0.hotkeys.replyDraft.isEmpty ? nil : $0.hotkeys.replyDraft },
                  handler: { [weak self] in self?.replyDraft.press() }),
            // Voice shortcut (hold to talk or press to toggle). Only registered with voice notes on, so a disabled feature owns no key.
            // The mode is read on every press, so flipping the switch in Settings applies to the next one.
            .init(name: "voice", hotKeyID: 4, text: { VoiceController.hotkey(in: $0) }, onRelease: { [weak self] in
                self?.chatModel.voice.shortcutReleased(holdToTalk: ConfigStore.shared.config.voice.holdToTalk)
            }, handler: { [weak self] in
                guard let self else { return }
                self.showActiveChat()
                self.chatModel.voice.shortcutPressed()
            }),
            // Dictation into the focused field of any app. Only registered with voice notes on; a press while recording stops.
            .init(name: "dictation", hotKeyID: 13, text: { DictationController.hotkey(in: $0) }, handler: { [weak self] in self?.dictation.shortcutPressed() }),
            // Start or stop a meeting transcript. Only registered with meetings on, and unbound by default.
            .init(name: "meeting", hotKeyID: 5, text: { MeetingController.hotkey(in: $0) }, handler: { [weak self] in self?.toggleMeeting() }),
            // Record a spoken message for the chat, or send what has been said so far. Only registered with voice notes on.
            .init(name: "voiceMode", hotKeyID: 10, text: { SpokenMessageController.hotkey(in: $0) }, handler: { [weak self] in self?.spokenMessages.press() }),
            // The desktop agent: records a request and carries it out on screen. Only registered with desktop control and voice notes on.
            .init(name: "desktopAgent", hotKeyID: DesktopAgentController.hotKeyID, text: { DesktopAgentController.hotkey(in: $0) },
                  handler: { [weak self] in self?.desktopAgent?.press() }),
        ])
        keys.onRefresh = { [weak self] failed, config in
            self?.dictationFn.update(shortcut: config.flatMap { DictationController.hotkey(in: $0) })
            if config != nil { self?.settingsModel.failedHotKeys = failed }
        }
        return keys
    }()

    private func registerHotKeys() {
        globalHotKeys.refresh()
    }

    // MARK: Reply draft

    private func replyDraftPrivacy() -> CapturePrivacy {
        let privacy = capture?.privacy ?? replyDraftFallbackPrivacy
        privacy.setExcluded(config.config.screenCapture.excludedApps)
        return privacy
    }

    /// What ironpet knows about the user and the people in the conversation: memory notes, open tasks and, when screen capture has
    /// stored any, recent screen text. Only stored data is read; nothing new is captured.
    private func replyDraftContext(for conversation: String) -> String {
        let memory = EntityMemoryStore.shared
        let names = ReplyDraft.names(in: conversation)
        let lowerNames = names.map { $0.lowercased() }
        let tasks = (taskStore?.suggestions ?? []).filter { item in
            let text = (item.title + " " + (item.waitingOn ?? "")).lowercased()
            return lowerNames.contains { text.contains($0) }
        }.prefix(5).map(\.title)
        var screen: [String] = []
        if config.config.screenCapture.enabled, let store = capture?.store {
            for name in names { screen += store.search(name, limit: 2).map(\.snippet) }
        }
        return ReplyDraft.contextBlock(me: memory.draftRecall(naming: conversation, bytes: 1_500,
                                                                    ownNames: ReplyDraft.userNames(fullName: NSFullUserName(), configured: config.config.replyDraft.myNames,
                                                                                                   identity: api?.memory?.userIdentity() ?? UserIdentity())),
                                       people: memory.recall(.people, project: nil, bytes: 2_000, naming: conversation),
                                       tasks: Array(tasks), screen: Array(screen.prefix(4)))
    }

    /// The user's sent messages from this app (only with screen capture on) and the enabled writing rules for the app or website
    /// plus the all-apps rules.
    private func replyDraftVoice(_ kind: ReplyKind, _ app: CaptureApp, _ title: String?, _ url: String?, _ conversation: String) -> String {
        ReplyVoice.block(store: capture?.store, captureEnabled: config.config.screenCapture.enabled, privacy: replyDraftPrivacy(), app: app,
                         windowTitle: title, url: url, conversation: conversation, kind: kind, rules: api.writingStyle.list())
    }

    /// The job host gate each background job asks on its tick (`IronPetAPI.runsJobs`).
    private var jobGate: () -> Bool { { [weak self] in self?.api?.runsJobs ?? true } }

    /// Once a day the active agent turns the messages capture stored into writing rules per app or website.
    private func runWritingStyleLearningIfDue() {
        let rules = WritingStyleStore.shared
        guard !TestControl.isEnabled, !writingStyleLearningRunning, config.config.screenCapture.enabled,
              WritingStyleLearning.isDue(lastRun: rules.lastLearningRun(), runsJobs: api?.runsJobs ?? true), let store = capture?.store else { return }
        let context = WritingStyleLearning.Context(capture: store, rules: rules, privacy: replyDraftPrivacy()) { [weak self] prompt in
            await self?.draftReply(prompt, scratch: "writing-style", timeout: WritingStyleLearning.timeout)
                ?? .failure(ReflectionError("ironpet is closing"))
        }
        writingStyleLearningRunning = true
        Task { [weak self] in
            await WritingStyleLearning.run(context)
            self?.writingStyleLearningRunning = false
        }
    }

    /// The agent picked in Settings (else the active one) drafts the reply: a tool-less turn on the picked model, else its cheap model.
    private func draftReply(_ prompt: String, scratch: String = "reply-draft", timeout: TimeInterval = 60) async -> Result<String, ReflectionError> {
        let agent = api.chats.activeAgentID
        let kind = api.agentRecords?.registry.list().first { $0.id == agent }?.agentCli ?? chat.agent.id
        let reader = config.config.replyDraft.reader(chatAgent: kind)
        return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: platform.processes, scratch: scratch, feature: .replyDraft,
                                         refusal: "\(PetName.current)'s reply draft only answers", settings: "General", timeout: timeout)
    }

    /// Pauses every IronPet shortcut while Settings records one, the global ones and the ones in menus and windows. `false` brings them back.
    private func suspendShortcuts(_ suspended: Bool) {
        ShortcutKeys.suspend(suspended)
        globalHotKeys.suspend(suspended)
        syncMenuShortcuts()
    }

    private func hookAgents(in config: Config) -> [HookInstaller.Agent] {
        config.integrations.activeAgents
    }

    private func setHooks(installed agents: [HookInstaller.Agent], quietly: Bool = false) {
        // A copy of the app with its own IRONPET_ROOT must not rewrite the user's real Cursor and Claude Code configs.
        guard !Paths.isIsolated else { return }
        do {
            try installer.install(agents)
        } catch {
            quietly ? NSLog("ironpet: could not refresh hooks: \(error)") : showError("Could not install agent hooks", error)
        }
    }

    private func setHooks(removed agents: [HookInstaller.Agent]) {
        guard !Paths.isIsolated else { return }
        do { try installer.uninstall(agents) } catch { showError("Could not remove agent hooks", error) }
    }

    private func showOnboarding() {
        let agent = OnboardingAgentModel()
        let spawner = platform.processes
        agent.installed = { await ACPProbe.installed(spawner: spawner) }
        agent.fetchModels = { await ACPProbe.models(for: $0, spawner: spawner) }
        agent.save = { [weak self] choice in
            guard let api = self?.api else { return }
            try await choice.save(setChatAgent: { try await api.chat.setAgent($0) }, setChatModel: { await api.chat.setModel($0) },
                                  updateConfig: { api.settings.update($0) })
        }
        let onboarding = OnboardingWindow(
            agent: agent,
            composio: composio,
            connections: connections,
            connectFlow: connectFlow,
            creation: petCreation,
            openSettings: { [weak self] tab in self?.showSettings(tab: tab) },
            saveAboutYou: { [weak self] answers, previous in
                guard let self else { return [:] }
                self.api.settings.update { $0.nudges = answers.nudges(over: $0.nudges) }
                return self.api.memory?.saveAboutYou(answers, previous: previous) ?? [:]
            },
            voiceKey: voiceKey,
            previewVoice: { [weak self] text in try await self?.api.voice.preview(text) }
        ) { [weak self] in
            self?.onboardingWindow = nil
            self?.finishOnboarding()
        }
        onboardingWindow = onboarding
        onboarding.show()
    }

    /// The drawing of an onboarding pet finished or failed. The user is told in a bubble even when the window is closed.
    private func petCreationChanged(_ state: PetCreation.State) {
        onboardingWindow?.petCreationChanged(state)
        onboardingHost.record(state)
        switch state {
        case .ready(_, let name):
            announcer.automation(AutomationNotice(id: "pet-created", symbol: "sparkles", tint: .good, title: "Your new pet is ready",
                                                  body: "\(name) has taken over from the pet you had.", expires: 15))
            petCreation.acknowledge()
        case .failed(_, let reason):
            announcer.automation(AutomationNotice(id: "pet-created", symbol: SharedSymbols.warning, tint: .warn, title: "Could not draw your pet",
                                                  body: "\(reason) Your current pet stays.", expires: 30))
        case .idle, .creating:
            break
        }
    }

    /// Not now and Start both land here. Steps save their own choices when the user confirms them, so this only writes
    /// config.json when none did, which makes the defaults visible and keeps the window from opening again.
    private func finishOnboarding() {
        if !FileManager.default.fileExists(atPath: Config.file.path) { try? config.config.save() }
        Task { await chat.refreshAgents() }
    }

    @objc func showSettings(_ sender: Any?) {
        showSettings(tab: nil)
    }

    /// Opens the Settings window, on `tab` when given, else on the last tab shown.
    func showSettings(tab: String?) {
        if let tab { settingsModel.tab = tab }
        settingsWindow.show()
    }

    @objc private func showScreenSettings() { showSettings(tab: "screen") }

    @objc private func showAutomationSettings(_ sender: Any?) {
        pet.showWindow(.automations)
    }

    func applicationWillTerminate(_ notification: Notification) {
        WakeWordController.shared.listener.setEnabled(false)
        spokenMessages.recorder.cancel()
        desktopAgent?.shutdown()
        meeting.prepareForQuit()
        agentPets?.stop()
        supervisor?.stopAll()
        chat.persistForRelaunch()
        chat.shutdown()
        jobs?.shutdownAll()
        automations?.stop()
        try? FileManager.default.removeItem(at: Paths.portFile)
        // Last: queued dashboard views, usage events and memory index writes, then every database and file write still on a queue.
        SyncFiles.shared?.waitForDashboardViews()
        UsageStore.shared?.flush()
        EntityMemoryStore.openStore?.index.flush()
        BackgroundIO.waitForAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if config.config.window.showPet {
            pet.show()
        } else if OwnWindowRegistry.shared.hasCoveringWindow(minimised: true) {
            NSApp.activate()
            bringForwardMinimisedWindow()
        } else if pet.isWindowVisible {
            NSApp.activate()
            pet.window.makeKeyAndOrderFront(nil)
            pet.window.focusInput()
        } else {
            reopenWindow()
        }
        return false
    }

    /// `ironpet://<id>` opens the record the id names. Other links, such as the pairing link for the phone, are not for the Mac.
    /// An audio file from Open With is imported as a meeting.
    func application(_ application: NSApplication, open urls: [URL]) {
        if api.meetings.startImport(of: urls) != nil { pet.showWindow(.transcripts) }
        for url in urls where !url.isFileURL {
            // A "Connect <App>" link in a chat opens Settings on Connect apps and starts that app's step.
            if ConnectLink.handle(url, openSettings: { showSettings(tab: $0) }, start: { slug in Task { await self.connectFlow.start(slug) } }) { continue }
            guard let id = RecordLinks.id(from: url) else { continue }
            guard let records = api.records else { return }
            switch records.resolve(id) {
            case .success(let found):
                openRecord(found)
            case .failure(let error):
                showError("Could not open \(id)", error)
            }
        }
    }

    /// Shows a record in the section that owns it. A record with no page of its own opens the nearest one.
    private func openRecord(_ found: RecordResolver.Found) {
        switch found.kind {
        case .job:
            openJob(found.key)
        case .auto, .run:
            pet.showWindow(.automations)
        case .notif:
            pet.openNotification(found.key)
        case .meeting:
            pet.windowModel.focusMeeting = found.key
            pet.showWindow(.transcripts)
        case .chat:
            pet.onOpenThread?(found.key)
        case .msg:
            // A message opens its thread; the message itself is not scrolled to yet.
            pet.onOpenThread?(String(found.key.prefix { $0 != "/" }))
        case .screen:
            pet.showWindow(.screen)
        case .page, .claim:
            pet.showWindow(.memory)
        case .inbox:
            pet.showWindow(.inbox)
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        hookMenuItems().forEach(menu.addItem)
        return menu
    }

    /// Starts the self-update check. A dev build never starts Sparkle (`UpdatePolicy`). A ready update waits while an agent turn,
    /// a voice note or a meeting recording is running, and installs when they end or when the user clicks the pet's badge.
    private func startUpdates(database: Database) {
        updates.localSchemaVersion = { database.schemaVersion }
        updates.activity = { [weak self] in
            guard let self else { return UpdatePolicy.Activity() }
            return UpdatePolicy.Activity(agentTurnRunning: chat.isRunning, voiceRecording: chatModel.voice.phase == .recording || chatModel.voice.phase == .opening,
                                         meetingRecording: [.recording, .finishing].contains(meeting.phase))
        }
        updates.onStateChange = { [weak self] in
            guard let self else { return }
            pet.view.updateReady = updates.isReady
        }
        updates.onReadyAndWaiting = { [weak self] version, busy in
            guard let self else { return }
            let name = config.config.pet.name
            announcer.automation(AutomationNotice(
                id: "update-ready", symbol: "arrow.down.circle.fill", tint: .info, title: "ironpet \(version) is ready",
                body: busy.map { "\(name) will restart to install it once \($0) is done, or now if you click Restart." }
                    ?? "\(name) restarts to install it in a moment.",
                buttons: [.init(title: "Restart now", primary: true) { [weak self] in self?.updates.installNow() },
                          .init(title: "Later") {}],
                systemNotification: true))
        }
        pet.view.onUpdateClick = { [weak self] in self?.updates.installNow() }
        settingsModel.updates = updates
        updates.start(config: config.config.updates)
    }

    @objc func checkForUpdates(_ sender: Any?) { updates.checkNow() }

    private func startServer() throws {
        try Paths.ensureRoot()
        let token = try loadToken()
        let server = EventServer(token: token) { [weak self] event in
            DispatchQueue.main.async { self?.handle(event) }
        }
        if TestControl.isEnabled {
            let control = TestControl(chat: chat, actions: TestControl.Actions(
                showChat: { [weak self] in self?.showChat() },
                buildPet: { [weak self] description in self?.requestPet(description) },
                chatWindowID: { [weak self] in self?.pet.windowNumber ?? 0 },
                chatFrame: { [weak self] in
                    guard let frame = self?.pet.window.frame, let screen = NSScreen.screens.first else { return .zero }
                    return CGRect(x: frame.minX, y: screen.frame.height - frame.maxY, width: frame.width, height: frame.height)
                },
                openSession: { [weak self] id in self?.openSession(id) },
                scrollChat: { [weak self] fraction, path, wheel in
                    // The transcript is the tallest scroll view; the composer's text view has one too.
                    @MainActor func find(_ view: NSView?) -> [NSScrollView] {
                        guard let view else { return [] }
                        return (view as? NSScrollView).map { [$0] } ?? [] + view.subviews.flatMap { find($0) }
                    }
                    let scrolls = find(self?.pet.window.contentView)
                    guard let scroll = scrolls.max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }), let doc = scroll.documentView else { return [String: Any]() }
                    let visible = scroll.contentView.bounds
                    // A wheel step of `wheel` pixels (positive scrolls up) sent to the transcript as the mouse would, for a reader's scroll.
                    if let wheel, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(wheel), wheel2: 0, wheel3: 0),
                       let event = NSEvent(cgEvent: cg) {
                        scroll.scrollWheel(with: event)
                    }
                    if let fraction {
                        // The range includes the room under the header and the composer when the scroll view has insets.
                        let insets = scroll.contentInsets
                        let range = max(0, doc.bounds.height + insets.top + insets.bottom - visible.height)
                        scroll.contentView.scroll(to: NSPoint(x: visible.minX, y: range * fraction - insets.top))
                        scroll.reflectScrolledClipView(scroll.contentView)
                    }
                    let now = scroll.contentView.bounds
                    let result: [String: Any] = ["top": now.minY, "bottomGap": doc.bounds.height - now.maxY, "content": doc.bounds.height, "viewport": now.height]
                    if let path {
                        if let view = self?.pet.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        }
                    }
                    return result
                },
                showSettings: { [weak self] tab, snapshot in
                    guard let self else { return 0 }
                    // A section of the ironpet window, such as "automations", opens that window instead.
                    if let section = tab.flatMap(IronPetSection.init(rawValue:)) {
                        pet.showWindow(section)
                        if let snapshot { _ = pet.snapshotWindow(to: URL(fileURLWithPath: snapshot)) }
                        return pet.windowNumber
                    }
                    showSettings(tab: tab)
                    if let snapshot { _ = settingsWindow.snapshot(to: URL(fileURLWithPath: snapshot)) }
                    return settingsWindow.windowNumber
                },
                capture: { [weak self] region in self?.captureScreen(region: region) },
                notificationAction: { [weak self] id, allow in self?.notifier.onApprovalAction?(id, allow) },
                signals: signals,
                meeting: meeting,
                meetingFrame: { [weak self] in
                    guard let screen = NSScreen.screens.first else { return .zero }
                    let showsBubble = self?.announcer.bubbles.bubbles.contains { $0.id == Self.meetingBubbleID } == true
                    let window: NSWindow? = self?.meetingPanel.isVisible == true ? self?.meetingPanel
                        : showsBubble && self?.bubblePanel.panel.isVisible == true ? self?.bubblePanel.panel : nil
                    guard let frame = window?.frame else { return .zero }
                    return CGRect(x: frame.minX, y: screen.frame.height - frame.maxY, width: frame.width, height: frame.height)
                },
                meetingMenuTitle: { [weak self] in self?.meetingMenuItem()?.title ?? "" },
                meetingRoomMenuTitle: { [weak self] in self?.roomMenuItem()?.title ?? "" },
                meetingUI: { [weak self] in
                    ((self?.announcer.bubbles.bubbles.contains { $0.id == Self.meetingBubbleID }) == true,
                     self?.pet.view.recording == .hidden)
                },
                meetingBubble: { [weak self] show in
                    if show { self?.showMeetingBubble() } else { self?.announcer.bubbles.dismiss(Self.meetingBubbleID) }
                },
                telegram: telegram,
                simulateCall: { [weak self] app, event in self?.simulateCall(app, event) },
                callOffer: { [weak self] in
                    self?.announcer.bubbles.bubbles.first { $0.id == Self.callBubbleID }?.title ?? ""
                },
                automations: automations,
                advanceClock: { [weak self] seconds in self?.testClockOffset += seconds },
                bubbles: { [weak self] in
                    (self?.announcer.bubbles.bubbles ?? []).map {
                        ["id": $0.id, "title": $0.title, "body": $0.body ?? "", "buttons": $0.actions.map(\.title), "lines": $0.lines.map(\.text)]
                    }
                },
                pressBubbleButton: { [weak self] id, title in
                    guard let store = self?.announcer.bubbles,
                          let action = store.bubbles.first(where: { $0.id == id })?.actions.first(where: { $0.title == title }) else { return false }
                    return (try? store.actions.runAction(bubble: id, action: action.id)) != nil
                },
                showBubble: { [weak self] id, title in
                    self?.announcer.bubbles.show(BubbleDraft(id: id, symbol: "bell", tint: .accent, title: title,
                                                             expires: Date().addingTimeInterval(120)))
                }
            ))
            control.onMeetingSummaryText = { [weak self] text, meeting in self?.suggestTasks(fromSummary: text, meeting: meeting) }
            control.screen = capture
            control.tasks = taskStore
            control.remote = remote
            control.clients = clients
            control.chatModel = chatModel
            control.welcomeBack = welcomeBack
            control.setIdleSeconds = { [weak self] seconds in self?.awayPresence.idleOverride = seconds }
            control.showInspector = { [weak self] in
                self?.pet.showWindow(.screen)
                return self?.pet.windowNumber ?? 0
            }
            control.buildBrief = { [weak self] kind in
                let weekdays = self?.automations.store.automations.first { $0.action.digest == kind.rawValue }?.trigger.weekdays
                return self?.brief?.brief(BriefRequest(kind: kind, weekdays: kind == .brief ? weekdays : nil))
            }
            control.windowState = { [weak self] in
                guard let self else { return [:] }
                var state = self.pet.windowState
                state["showPet"] = self.config.config.window.showPet
                switch NSApp.activationPolicy() {
                case .regular: state["activationPolicy"] = "regular"
                case .accessory: state["activationPolicy"] = "accessory"
                default: state["activationPolicy"] = "prohibited"
                }
                state["menuBarVisible"] = self.menuBar.isVisible
                if self.pet.hasBuiltWindow {
                    state["windowKey"] = self.pet.window.isKeyWindow
                    state["composerFocused"] = self.pet.window.composerHasFocus
                }
                state["bubblePanelVisible"] = self.bubblePanel.panel.isVisible
                state["bubblePanelKey"] = self.bubblePanel.panel.isKeyWindow
                state["bubblesListed"] = self.bubblePanel.shownIDs
                return state
            }
            control.closeWindow = { [weak self] which in
                if which == "settings" { self?.settingsWindow.close() }
                else if which == "minimise" { self?.pet.window.miniaturize(nil) }
                else { self?.pet.closeWindow() }
            }
            control.spokenMessages = spokenMessages
            control.jobs = { [weak self] in self?.jobs }
            control.memory = memory
            control.memorySettings = settingsModel.memory
            control.benchDesktop = benchDesktopRoutes()
            control.benchSeed = { [weak self] body in
                guard let self, let api = self.api else { return ["ok": false, "error": "no api"] }
                return BenchSeed.run(body, api: api, meetingsRoot: meetings.root) { [weak self] in self?.meetings.reload() }
            }
            control.benchSync = { [weak self] count in
                guard let api = self?.api else { return ["ok": false] }
                return BenchSeed.sync(count, api: api)
            }
            control.benchSyncDashboards = { [weak self] count in
                guard let api = self?.api else { return ["ok": false] }
                return BenchSeed.syncDashboards(count, api: api)
            }
            testControl = control
            server.onTest = { request, respond in
                DispatchQueue.main.async { respond(control.handle(request)) }
            }
            NSLog("ironpet: test mode enabled")
        }
        let snapshot = StatusSnapshot()
        snapshot.setAutomations { [weak self] in
            guard let service = self?.automations else { return [] }
            let devices = service.store.automations.contains { $0.host != nil } ? service.devices() : nil
            return service.store.automations.map { a in
                var entry = service.summary(a, devices: devices)
                entry["recentRuns"] = service.history(a.id, limit: 5)
                return entry
            }
        }
        server.status = { respond in
            DispatchQueue.main.async { respond(snapshot.request()) }
        }
        pet.onRefresh = { [weak self] mood in
            guard let self else { return }
            self.syncBubbleSuppression()
            snapshot.update(store: self.store, mood: mood)
            self.refreshMenuBarState()
        }
        server.onAgentAPI = { [weak self] request, respond in
            MCPEndpoint.route(request, automations: { self?.api?.automations }, tasks: { self?.api?.tasks }, screen: { self?.api?.screen },
                              desktop: { self?.api?.desktop }, memory: { self?.api?.memory }, assistant: { self?.api?.assistant },
                              notifications: { self?.api?.notifications }, records: { self?.api?.records }, agentRecords: { self?.api?.agentRecords },
                              chat: { self?.api?.chat }, dashboards: { self?.api?.dashboards }, journal: { self?.api?.journal },
                              devices: { self?.deviceTools }, composio: { self?.composio },
                              apps: { self?.appsService },
                              deviceApps: { self?.deviceCalendarTools },
                              settings: {
                                  guard let self, let api = self.api else { return nil }
                                  return SettingsMCP.Services(api: api, composio: self.composio) { [weak self] approval in
                                      if let override = DesktopService.approver { return await override(approval) }
                                      return await self?.desktopApprovals?.ask(approval) ?? false
                                  }
                              },
                              respond: respond)
        }
        try server.start()
        self.server = server
        registerMCPServer()
        try String(server.port).write(to: Paths.portFile, atomically: true, encoding: .utf8)
        NSLog("ironpet: listening on 127.0.0.1:\(server.port)")
    }

    private func handle(_ event: HookEvent) {
        store.ingest(event, trackAgents: config.config.integrations.trackAgents)
    }

    private func loadToken() throws -> String {
        if let existing = try? String(contentsOf: Paths.tokenFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), existing.count >= 32 {
            return existing
        }
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try token.write(to: Paths.tokenFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.tokenFile.path)
        return token
    }

    /// The chat of `agent`, or of the pet the window shows when none is named: closes the window when that chat is on screen and
    /// focused, and shows it otherwise.
    func toggleChat(agent: String? = nil) {
        let id = agent ?? pet.windowModel.chatAgentID
        if pet.isChatVisible, pet.windowModel.chatAgentID == id, pet.window.isKeyWindow, NSApp.isActive {
            pet.closeWindow()
        } else {
            showChat(agent: id)
        }
    }

    /// Whether agent 1's own chat is the page on screen. Spoken messages and the voice controller ask this about agent 1 only.
    var agentOneChatVisible: Bool { pet.isChatVisible && pet.windowModel.chatAgentID == AgentOwner.defaultID }

    /// The chat session of an agent: agent 1's, or the one its pet runs.
    func chatSession(_ id: String) -> ChatSession? {
        id == AgentOwner.defaultID ? chat : agentPets?.pets[id]?.session
    }

    /// The chat model of an agent, as `chatSession` has the session.
    func chatViewModel(_ id: String) -> ChatViewModel? {
        id == AgentOwner.defaultID ? chatModel : agentPets?.pets[id]?.chat
    }

    /// Cmd+Tab and the Dock icon: Chat opens as `showChat()` does, any other section reopens as it was.
    private func reopenWindow() {
        if pet.windowModel.section == .chat { showChat(agent: pet.windowModel.chatAgentID) } else { pet.reopenWindow() }
    }

    /// Opening the chat never changes its session or folder. Only the user does, with New Chat, the folder picker
    /// or a saved thread. Shows the window on `agent`'s chat. Agent 1's unless a caller names another pet.
    func showChat(agent: String = AgentOwner.defaultID) {
        let front = NSWorkspace.shared.frontmostApplication
        let model = chatViewModel(agent) ?? chatModel
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
            // Read before ironpet activates, so focus has not left the other app. No selection clears any previous chip.
            model?.attachedSelection = FrontSelectionReader.read(from: front)
        }
        pet.showChat(of: agent)
    }

    /// The Chat section came on screen (the hotkey, a click on a pet, the sidebar), switched to another pet, or left the screen.
    /// Only the pet on screen has a visible session, which is what unread counts, bubbles and spoken replies follow.
    private func chatShown(_ shown: Bool) {
        let agent = pet.windowModel.chatAgentID
        chatModel.spokenInChat = shown && agent == AgentOwner.defaultID && spokenMessages.recorder.isActive
        spokenMessages.chatVisibilityChanged()
        let previous = visibleChatAgent
        visibleChatAgent = shown ? agent : nil
        if let previous, previous != visibleChatAgent { chatSession(previous)?.isVisible = false }
        guard shown, let session = chatSession(agent) else {
            wispr.stop()
            chat.isVisible = false
            pet.refreshMood()
            agentPets?.refreshMoods()
            refreshWindowMoods()
            return
        }
        session.prepareForShow()
        session.isVisible = true
        wispr.start()
        pet.refreshMood()
        agentPets?.refreshMoods()
        refreshWindowMoods()
        pet.window.focusInput()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, pet.isChatVisible else { return }
            // Cooperative activation can be refused for a background app; force it so Wispr Flow
            // sees ironpet as the frontmost app.
            if !NSApp.isActive { NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps]) }
            pet.window.makeKeyAndOrderFront(nil)
            pet.window.focusInput()
        }
    }

    /// Captures the front window (or a dragged region) before ironpet activates, then opens the chat with it.
    private func captureScreen(region: Bool) {
        guard ScreenCapture.hasPermission else {
            ScreenCapture.requestPermission()
            announcer.chat("Allow Screen Recording for ironpet, then try again",
                           detail: "System Settings → Privacy & Security → Screen Recording.")
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        let target = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? previousApp : front
        if pet.isWindowVisible { pet.window.orderOut(nil) }
        pet.isCapturing = true
        Task { @MainActor in
            defer { pet.isCapturing = false }
            let shot = region ? await ScreenCapture.captureRegion() : await ScreenCapture.captureWindow(of: target)
            if let shot { chatModel.attach(shot) }
            if shot != nil || chat.isVisible { showChat() }
        }
    }

    /// Hands focus back to the app the user was in before opening the chat.
    private func restorePreviousApp() {
        if NSApp.isActive { previousApp?.activate() }
        previousApp = nil
    }

    func openSession(_ id: String) {
        guard let session = store.sessions[id] else { return }
        pet.jump(to: session)
    }

    /// Sends `prompt` to the agent in the current chat and folder. Without `show`, the chat stays hidden and Ghost says when the agent
    /// needs something. When the chat is busy with a turn or an approval, nothing is replaced: a bubble offers to send it.
    func sendToChat(_ prompt: String, show: Bool, title: String, busyBody: String) {
        if chat.isRunning || !chat.approvals.isEmpty {
            announcer.automation(AutomationNotice(
                id: "automation-chat:\(title)", symbol: "wrench.and.screwdriver.fill", tint: .warn, title: title, body: busyBody,
                buttons: [.init(title: "Send", primary: true) { [weak self] in self?.sendToChat(prompt, show: true, title: title, busyBody: busyBody) },
                          .init(title: "Not now") {}]))
            return
        }
        let sent = sendInCurrentChat(prompt)
        // Without a folder the prompt waits in the input, so show the chat for the user to pick one.
        if show || !sent { showChat() } else {
            announcer.automation(AutomationNotice(
                id: "automation-chat:\(title)", symbol: "wrench.and.screwdriver.fill", tint: .info, title: title,
                body: "Asked \(chat.agent.name) to fix it.", buttons: [.init(title: "Open chat", primary: true) { [weak self] in self?.showChat() }], expires: 20))
        }
    }

    /// "Ask Ghost": opens the chat in the current session and folder with the prompt ready to send. A draft the user
    /// was typing stays below the prompt, separated by a blank line.
    func ask(_ prompt: String) {
        showChat()
        let draft = chatModel.input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A second press on the same Ask leaves the input as it is.
        if draft.hasPrefix(prompt) { return }
        chatModel.prefill(draft.isEmpty ? prompt : prompt + "\n\n" + draft)
    }

    /// Sends `prompt` in the current session and folder. A draft the user was typing and any attachments come back
    /// after the send. If the send does not go through (no folder chosen yet), the prompt waits in the input above
    /// the draft, and prefill keeps the dictation auto-send from firing on it.
    @discardableResult
    private func sendInCurrentChat(_ prompt: String) -> Bool {
        // The prompt goes in as its own message, so the draft and its attachments are never touched when it is taken.
        switch chat.submitLocal(prompt, files: [], reply: nil) {
        case .sent, .queued, .toJob:
            return true
        case .needsFolder, .ignored:
            let draft = chatModel.input
            chatModel.prefill(draft.isEmpty ? prompt : prompt + "\n\n" + draft)
            return false
        }
    }

    /// "Build a new pet": opens the chat and sends the request in the current thread. The session and folder stay as
    /// they are. A draft the user was typing comes back after the send. While the agent is running, or before a folder
    /// is chosen, the request waits in the input box instead.
    private func requestPet(_ description: String) {
        showChat()
        PetPrompt.ensureSkillInstalled()
        sendInCurrentChat(PetPrompt.build(description: description))
    }

    // MARK: Meetings

    /// Shows the panel while a meeting is being set up, recorded or wrapped up, and hides it otherwise.
    ///
    /// The picker is a small window. Once recording starts, the status lives in a pet bubble. The user can hide that
    /// bubble, and the pet then shows a Recording button that brings it back.
    /// Hands a meeting summary to the inbox scan, the only code that adds items to the Inbox. The summary marks the owner of each
    /// action item, and the scan files the user's own. It runs with the scheduled scan off. The reader is the agent that wrote the summary.
    private func suggestTasks(fromSummary text: String, meeting: URL, agent: String? = nil) {
        guard let scanner = inboxScanner else { return }
        let reader = agent ?? config.config.meetings.summaryAgent
        if TestControl.isEnabled {
            Task { _ = await scanner.scanNow(.meeting(folder: meeting, summary: text, agent: reader)) }
        } else {
            scanner.scanMeeting(folder: meeting, summary: text, agent: reader)
        }
    }

    /// One info bubble for suggestions that just arrived, from a meeting, a watcher or screen capture. They wait in the Inbox
    /// until the user or an agent marks them done or removes them.
    /// `bubble` overrides the switch the origin implies, for the scan, which has its own.
    private func offerSuggestions(_ added: [TaskSuggestion], bubble: Bool? = nil) {
        guard !added.isEmpty else { return }
        for suggestion in added { activity?.record(.taskSuggested(suggestion)) }
        announcer.taskSuggestions(added, review: { [weak self] in self?.showTasks() },
                                  bubble: (bubble ?? Self.showsSuggestionBubble(for: added, config: config.config)) && config.config.nudges.allowsAnnouncement(at: Date()))
    }

    /// A meeting's bubble follows its own switch. Suggestions from an automation always get theirs.
    static func showsSuggestionBubble(for added: [TaskSuggestion], config: Config) -> Bool {
        guard let first = added.first else { return false }
        if case .meeting = first.origin { return config.tasks.meetingSuggestionBubbles }
        return true
    }

    private func showTasks() {
        pet.showWindow(.inbox)
    }

    /// Sums up what happened when the user comes back after being away. Samples the idle time every 2 s, because the
    /// automation clock's 30 s tick would leave the user waiting for the summary.
    private func setUpWelcomeBack(_ log: ActivityLog, tasks: TaskStore) {
        var env = WelcomeBack.Environment()
        env.presence = SessionPresence(registry: clients, local: awayPresence)
        let presence = Presence(
            meetingActive: { [weak self] in self.map { [.recording, .finishing, .summarizing].contains($0.meeting.phase) } ?? false },
            detectedCalls: { [weak self] in self?.callMonitor.flatMap { $0.isRunning ? $0.detector.activeApps : nil } },
            micCalls: awayPresence.micCalls)
        env.isPresent = presence.isPresent
        env.presenceNotNeeded = awayPresence.stopMicWatch
        env.isEnabled = {
            let config = ConfigStore.shared.config
            return config.welcomeBack.enabled && config.nudges.allowsAnnouncement(at: Date())
        }
        env.threshold = { ConfigStore.shared.config.reminders.idleResetMinutes * 60 }
        let welcome = WelcomeBack(log: log, bubbles: announcer.bubbles, env: env)
        welcome.live = { [weak self, tasks] in
            guard let self else { return .init() }
            return WelcomeBack.liveState(sessions: Array(store.sessions.values), signals: signals.signals,
                                         suggestions: tasks.suggestions, now: Date())
        }
        welcome.show = { [weak self] digest, away in
            self?.announcer.welcomeBack(digest, away: away, open: { self?.open($0) }, showAll: { self?.pet.showWindow(nil) })
        }
        welcomeBack = welcome
        startJob(BackgroundJobs.welcomeBack) { [weak welcome] in
            welcome?.tick()
        }
    }

    /// A line of a summary bubble. A session that has ended since is opened from what the activity log kept about it.
    private func open(_ target: ActivityDigest.Target) {
        switch target {
        case .session(let id, let workspace, let app, let iterm):
            if store.sessions[id] != nil { return openSession(id) }
            if let job = Job.id(fromSessionKey: id) { return openJob(job) }
            guard let source = AgentSource(rawValue: String(id.prefix { $0 != ":" })) else { return pet.showWindow(.agents) }
            var session = AgentSession(id: id, source: source)
            session.origin = SessionOrigin(workspace: workspace, itermSessionID: iterm, ownerBundleID: app)
            SourceJumper.jump(to: session)
        case .agents: pet.showWindow(.agents)
        case .alerts: pet.showWindow(.alerts)
        case .tasks: showTasks()
        case .automations: pet.showWindow(.automations)
        case .chat: showChat()
        case .url(let url), .file(let url): NSWorkspace.shared.open(url)
        }
    }

    private func syncMeetingPanel() {
        if callPrompt.phaseChanged() { announcer.bubbles.dismiss(Self.callBubbleID) }
        let bubbles = announcer.bubbles
        switch meeting.phase {
        case .idle:
            meetingPanel.dismiss()
            meetingBubbleHidden = false
            removeMeetingBubble()
        case .choosing:
            meetingBubbleHidden = false
            removeMeetingBubble()
            meetingPanel.present(near: activeAnchorFrame())
        default:
            meetingPanel.dismiss()
            if !meetingBubbleHidden, !bubbles.bubbles.contains(where: { $0.id == Self.meetingBubbleID }) {
                bubbles.show(BubbleDraft(id: Self.meetingBubbleID, symbol: "record.circle", tint: .red, title: "Meeting",
                                         contentKind: .meeting))
            }
        }
        pet.setRecording(meeting.phase == .recording || meeting.phase == .finishing || meeting.phase == .summarizing
                         ? (meetingBubbleHidden ? .hidden : .shown) : .none)
        pet.refreshMood()
    }

    static let meetingBubbleID = "meeting"
    static let callBubbleID = "meeting-call"
    static let roomBubbleID = "meeting-room"

    // MARK: Call detection

    /// The first poll answers empty, so polling starts when voice notes are turned on rather than when a reply ends.
    /// While the meeting call monitor runs, it answers instead and this watch stays off.
    private func syncSpeechQuiet() {
        // Replies are read on their own only after a spoken message, which needs voice notes. Without them, polling would run for everyone by default.
        let speaks = config.config.voice.enabled
        if speaks, callMonitor?.isRunning != true { _ = speechMic.calls() } else { speechMic.stop() }
    }

    /// Watches the microphone while meetings and call offers are on, and stops otherwise.
    private func startCallMonitor() {
        let meetings = config.config.meetings
        let on = meetings.enabled && meetings.offerToRecordCalls
        if on, callMonitor == nil {
            let detector = CallDetector(source: { [] }, ignored: { ConfigStore.shared.config.meetings.ignoredMicApps })
            detector.onStarted = { [weak self] app in self?.callEvent(app, started: true) }
            detector.onEnded = { [weak self] app in self?.callEvent(app, started: false) }
            callMonitor = CallMonitor(detector: detector)
        }
        if on { callMonitor?.start() } else {
            callMonitor?.stop()
            announcer.bubbles.dismiss(Self.callBubbleID)
        }
    }

    private func callEvent(_ app: String, started: Bool) {
        let action = started ? callPrompt.callStarted(app) : callPrompt.callEnded(app)
        if !started, case .none = action { announcer.bubbles.dismiss(Self.callBubbleID) }
        switch action {
        case .offerRecord(let id): showCallBubble(id, stop: false)
        case .offerStop(let id): showCallBubble(id, stop: true)
        case nil: break
        }
    }

    private func appName(_ bundleID: String) -> String {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }?.localizedName
            ?? (bundleID == "net.whatsapp.WhatsApp" ? "WhatsApp" : bundleID)
    }

    private func showCallBubble(_ bundleID: String, stop: Bool) {
        let name = appName(bundleID)
        let close: () -> Void = { [weak self] in self?.announcer.bubbles.dismiss(Self.callBubbleID) }
        let actions: [BubbleDraft.Button] = stop
            ? [.init("stop", "Stop recording", style: .primary) { [weak self] in
                    if self?.callPrompt.stopPressed() == true { self?.meeting.stop() }
                    close()
                },
               .init("keep", "Keep recording") { [weak self] in
                    self?.callPrompt.stopOfferClosed()
                    close()
                }]
            : CallOffer.recordActions(
                bundleID: bundleID, name: name, ignore: micIgnore,
                record: { [weak self] in self?.recordCall(bundleID, name: name) },
                notNow: { [weak self] in self?.callPrompt.notNow(bundleID) },
                close: close)
        announcer.bubbles.show(BubbleDraft(id: Self.callBubbleID, symbol: "phone.fill", tint: .red,
                                      title: stop ? "Call ended. Stop recording?" : "Looks like a call in \(name). Record it?",
                                      actions: actions))
    }

    /// Opens the picker with the call's app chosen and starts, like the user pressing Start there.
    private func recordCall(_ bundleID: String, name: String) {
        guard meeting.phase == .idle || meeting.phase == .done else { return }
        meeting.showPicker()
        guard meeting.phase == .choosing else { return }
        callPrompt.accepted(bundleID)
        meeting.choice = .app(AudioApp(bundleID: bundleID, name: name))
        meeting.start()
    }

    // MARK: Room suggestions

    /// Looks at the calendar every 30 seconds while the setting is on. Calendar access is asked for when the user turns
    /// the setting on, never here, so without it the reader answers empty.
    private func syncRoomSuggestions() {
        let meetings = config.config.meetings
        if meetings.enabled && meetings.suggestRoomRecordings {
            guard roomJob == nil else { return }
            roomJob = RepeatingJob(BackgroundJobs.roomSuggestions) { [weak self] in self?.roomSuggester.poll() }
            roomJob?.start()
            roomSuggester.poll()
        } else {
            roomJob?.stop()
            roomJob = nil
            announcer.bubbles.dismiss(Self.roomBubbleID)
        }
    }

    private func showRoomBubble(_ event: CalendarEvent) {
        let close: () -> Void = { [weak self] in self?.announcer.bubbles.dismiss(Self.roomBubbleID) }
        announcer.bubbles.show(BubbleDraft(
            id: Self.roomBubbleID, symbol: "person.2.fill", tint: .red,
            title: "\(event.title) is starting in a room. Record it?",
            actions: [
                .init("record", "Record in the room", style: .primary) { [weak self] in
                    close()
                    self?.recordRoom(event)
                },
                .init("not-now", "Not now") { [weak self] in
                    self?.roomSuggester.dismissed(event)
                    close()
                },
            ]))
    }

    /// Opens the picker with Room chosen and starts, like the user pressing Start there, named after the event.
    private func recordRoom(_ event: CalendarEvent) {
        guard meeting.phase == .idle || meeting.phase == .done else { return }
        meeting.showPicker()
        guard meeting.phase == .choosing else { return }
        roomSuggester.accepted(event)
        meeting.choice = .room
        meeting.pendingTitle = event.title
        meeting.start()
    }

    private func simulateCall(_ bundleID: String, _ event: String) {
        switch event {
        case "record": recordCall(bundleID, name: appName(bundleID))
        case "not-now":
            callPrompt.notNow(bundleID)
            announcer.bubbles.dismiss(Self.callBubbleID)
        case "ended": callEvent(bundleID, started: false)
        default: callEvent(bundleID, started: true)
        }
    }

    private func removeMeetingBubble() {
        meetingBubbleRemoving = true
        announcer.bubbles.dismiss(Self.meetingBubbleID)
        meetingBubbleRemoving = false
    }

    /// The user closed the meeting bubble. Closing "Meeting saved" ends the meeting view; closing it while recording
    /// only hides it, and the pet's Recording button shows it again.
    private func meetingBubbleClosed(_ id: String) {
        guard id == Self.meetingBubbleID, !meetingBubbleRemoving else { return }
        if meeting.phase == .done {
            meeting.dismiss()
        } else {
            meetingBubbleHidden = true
            syncMeetingPanel()
        }
    }

    private func showMeetingBubble() {
        meetingBubbleHidden = false
        syncMeetingPanel()
    }

    private func toggleMeeting() {
        if meeting.phase == .recording {
            meeting.stop()
        } else {
            meeting.showPicker()
        }
    }

    @objc private func startMeeting(_ sender: Any?) {
        meeting.showPicker()
    }

    /// Opens the picker with Room chosen. The user still presses Start recording.
    @objc private func startRoomMeeting(_ sender: Any?) {
        meeting.showPicker()
        guard meeting.phase == .choosing else { return }
        meeting.choice = .room
    }

    @objc private func stopMeeting(_ sender: Any?) {
        meeting.stop()
    }

    private func roomMenuItem() -> NSMenuItem? {
        guard config.config.meetings.enabled, meeting.phase != .recording else { return nil }
        let item = NSMenuItem(title: "Record meeting in the room", action: #selector(startRoomMeeting), keyEquivalent: "")
        item.target = self
        item.isEnabled = !meeting.isBusy
        return item
    }

    private func meetingMenuItem() -> NSMenuItem? {
        guard config.config.meetings.enabled else { return nil }
        if meeting.phase == .recording {
            let item = NSMenuItem(title: "Stop meeting transcript", action: #selector(stopMeeting), keyEquivalent: "")
            item.target = self
            return item
        }
        let item = NSMenuItem(title: "Start meeting transcript…", action: #selector(startMeeting), keyEquivalent: "")
        item.target = self
        item.isEnabled = !meeting.isBusy
        return item
    }

    /// Adds the transcript, and the summary if there is one, to the current chat. Never changes the chat's
    /// session or folder.
    private func openMeetingInChat(_ files: [URL]) {
        chatModel.attach(files)
        showChat()
    }

    func hookMenuItems() -> [NSMenuItem] {
        let hidePet = NSMenuItem(title: "Hide pet (menu bar mode)", action: #selector(toggleShowPet(_:)), keyEquivalent: "")
        let system = NSMenuItem(title: "Also show macOS notifications", action: #selector(toggleSystemNotifications), keyEquivalent: "")
        system.state = announcer.alsoSystemNotifications ? .on : .off
        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.state = LoginItem.isEnabled ? .on : .off
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: "")
        ShortcutKeys.bind(settings, to: "app.settings")
        for item in [hidePet, system, login, settings] { item.target = self }
        return [meetingMenuItem(), roomMenuItem(), captureMenuItem(), newDesktopConversationMenuItem(), hidePet, settings, automationsMenuItem(), integrationsMenuItem(), system, login]
            .compactMap { $0 } + versionMenuItems()
    }

    // MARK: - Menu bar mode

    /// Switches between desktop pet mode (`showPet == true`, floating pet windows) and menu bar mode (`showPet == false`, single menu
    /// bar icon). The app stays a regular app in both, so the Dock icon and Cmd+Tab entry stay.
    private func applyPetVisibility(_ showPet: Bool, initial: Bool) {
        menuBar.setVisible(!showPet)
        dockIcon.update(sprite: config.config.pet.sprite, force: !initial)
        if showPet {
            pet.show()
            agentPets?.setVisible(true)
            bubblePanel.setKeepOnTop(config.config.window.keepOnTop)
            bubblePanel.follow(pet.panel.frame, anchoredToMenuBar: false)
        } else {
            pet.hide()
            agentPets?.setVisible(false)
            refreshMenuBarState()
            bubblePanel.setKeepOnTop(true)
            bubblePanel.follow(menuBar.anchorFrame, anchoredToMenuBar: true)
        }
    }

    /// Anchor frame for bubbles, the main window, the meeting picker, and the desktop helper.
    func activeAnchorFrame() -> CGRect {
        config.config.window.showPet ? pet.panel.frame : menuBar.anchorFrame
    }

    func refreshMenuBarState() {
        guard !config.config.window.showPet else { return }
        let inboxCount = taskStore?.suggestions.count ?? 0
        let desktopActive = desktopAgent?.isModeOn == true
        let meetingRecording = meeting.phase == .recording || meeting.phase == .finishing || meeting.phase == .summarizing
        let state = MenuBarState.make(
            petName: config.config.pet.name,
            mood: PetMood(rawValue: pet.state.mood) ?? .idle,
            badge: pet.state.badge,
            inboxCount: inboxCount,
            desktopActive: desktopActive,
            meetingRecording: meetingRecording
        )
        menuBar.update(state: state, sprite: config.config.pet.sprite)
    }

    @objc private func toggleShowPet(_ sender: Any?) {
        config.update { $0.window.showPet.toggle() }
    }

    @objc private func menuBarOpenChat(_ sender: Any?) { showChat() }
    @objc private func menuBarOpenAgentChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        openAgentChat(id)
    }
    @objc private func menuBarOpenInbox(_ sender: Any?) { pet.showWindow(.inbox) }
    @objc private func menuBarOpenAgents(_ sender: Any?) { pet.showWindow(.agents) }
    @objc private func menuBarOpenAlerts(_ sender: Any?) { pet.showWindow(.alerts) }
    @objc private func menuBarOpenDashboard(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        pet.windowModel.open(dashboard: id)
        pet.showWindow(.dashboard)
    }
    @objc private func menuBarCaptureWindow(_ sender: Any?) { captureScreen(region: false) }
    @objc private func menuBarCaptureRegion(_ sender: Any?) { captureScreen(region: true) }
    @objc private func menuBarVoiceMode(_ sender: Any?) { spokenMessages.press() }

    private func makeMenuBarMenu() -> NSMenu {
        let menu = NSMenu()
        let cfg = config.config
        let name = cfg.pet.name

        func item(_ title: String, shortcut: String? = nil, action: Selector, represented: Any? = nil) -> NSMenuItem {
            let label = shortcut.flatMap(Shortcut.display).map { "\(title)  \($0)" } ?? title
            let entry = NSMenuItem(title: label, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = represented
            return entry
        }

        menu.addItem(item("Chat with \(name)", shortcut: cfg.hotkeys.chat, action: #selector(menuBarOpenChat(_:))))
        if let extras = agentPets?.pets.values.sorted(by: { $0.slot.index < $1.slot.index }), !extras.isEmpty {
            for extra in extras {
                menu.addItem(item("Chat with \(extra.slot.name)", action: #selector(menuBarOpenAgentChat(_:)), represented: extra.slot.agentID))
            }
        }

        menu.addItem(.separator())
        let inboxCount = taskStore?.suggestions.count ?? 0
        menu.addItem(item(inboxCount > 0 ? "Inbox (\(inboxCount))" : "Inbox", action: #selector(menuBarOpenInbox(_:))))
        if cfg.integrations.trackAgents {
            menu.addItem(item("Agents", action: #selector(menuBarOpenAgents(_:))))
        }
        let alertCount = signals.signals.count
        menu.addItem(item(alertCount > 0 ? "Alerts (\(alertCount))" : "Alerts", action: #selector(menuBarOpenAlerts(_:))))
        if let dashboards = api?.dashboards.list(), !dashboards.isEmpty {
            let dashItem = NSMenuItem(title: "Dashboards", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for dashboard in dashboards {
                sub.addItem(item(dashboard.title, action: #selector(menuBarOpenDashboard(_:)), represented: dashboard.id))
            }
            dashItem.submenu = sub
            menu.addItem(dashItem)
        }

        menu.addItem(.separator())
        menu.addItem(item("Ask about front window", shortcut: cfg.hotkeys.captureWindow, action: #selector(menuBarCaptureWindow(_:))))
        menu.addItem(item("Ask about a region", shortcut: cfg.hotkeys.captureRegion, action: #selector(menuBarCaptureRegion(_:))))

        var contextual: [NSMenuItem] = []
        if cfg.voice.enabled {
            contextual.append(item("Voice mode", shortcut: cfg.hotkeys.voiceMode, action: #selector(menuBarVoiceMode(_:))))
        }
        if let m = meetingMenuItem() { contextual.append(m) }
        if let r = roomMenuItem() { contextual.append(r) }
        if let d = newDesktopConversationMenuItem() { contextual.append(d) }
        if !contextual.isEmpty {
            menu.addItem(.separator())
            contextual.forEach(menu.addItem)
        }

        menu.addItem(.separator())
        menu.addItem(item("Show pet on screen", action: #selector(toggleShowPet(_:))))
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: "")
        settings.target = self
        ShortcutKeys.bind(settings, to: "app.settings")
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ironpet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        ShortcutKeys.bind(quit, to: "app.quit")
        menu.addItem(quit)
        return menu
    }

    /// "New conversation" for the desktop agent, shown while it remembers earlier requests.
    private func newDesktopConversationMenuItem() -> NSMenuItem? {
        guard let earlier = desktopAgent?.earlierRequests, earlier > 0 else { return nil }
        let item = NSMenuItem(title: "New desktop conversation (remembers \(earlier) request\(earlier == 1 ? "" : "s"))",
                              action: #selector(newDesktopConversation), keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func newDesktopConversation() { desktopAgent?.newConversation() }

    private static let appVersion = AppVersion(info: Bundle.main.infoDictionary)

    /// A disabled line with the version, then "Copy version" with its shortcut, if one is set.
    private func versionMenuItems() -> [NSMenuItem] {
        let line = NSMenuItem(title: Self.appVersion.label, action: nil, keyEquivalent: "")
        line.isEnabled = false
        let shortcut = Shortcut.display(config.config.hotkeys.copyVersion)
        let copy = NSMenuItem(title: shortcut.map { "Copy version  \($0)" } ?? "Copy version", action: #selector(copyVersion(_:)), keyEquivalent: "")
        copy.target = self
        let check = NSMenuItem(title: "Check for updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        check.target = self
        check.isEnabled = updates.canCheck
        return [.separator(), line, copy, check]
    }

    @objc func copyVersion(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.appVersion.copyText, forType: .string)
    }

    @objc private func showAbout(_ sender: Any?) {
        let version = Self.appVersion
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "ironpet",
            .applicationVersion: version.isDev ? "\(version.version) dev" : version.version,
        ]
        if let build = version.build { options[.version] = build }
        if let commit = version.commit {
            options[.credits] = NSAttributedString(string: "Commit \(commit)", attributes: [.font: NSFont.systemFont(ofSize: 11)])
        }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    private func integrationsMenuItem() -> NSMenuItem {
        let config = config.config.integrations
        let mcp = NSMenuItem(title: "Share MCP sign-ins across folders…", action: #selector(toggleMCPSharing), keyEquivalent: "")
        mcp.state = config.shareMCPSignIns ? .on : .off
        let submenu = NSMenu()
        for item in [mcp] {
            item.target = self
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Integrations", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// Every automation with a switch.
    private func automationsMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        for a in automations.store.automations {
            let item = NSMenuItem(title: a.name, action: #selector(toggleAutomation(_:)), keyEquivalent: "")
            item.representedObject = a.id
            item.state = a.enabled ? .on : .off
            item.target = self
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let logs = NSMenuItem(title: "Show logs…", action: #selector(showAutomationLogs), keyEquivalent: "")
        logs.target = self
        submenu.addItem(logs)
        let more = NSMenuItem(title: "Edit automations…", action: #selector(showAutomationSettings(_:)), keyEquivalent: "")
        more.target = self
        submenu.addItem(more)
        let item = NSMenuItem(title: "Automations", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func showAutomationLogs() {
        pet.closeWindow()
        logWindow.show()
    }

    @objc private func toggleAutomation(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        try? automations.store.update(id, agent: nil) { $0.enabled.toggle() }
    }

    @objc private func toggleMCPSharing() {
        if !config.config.integrations.shareMCPSignIns, !IntegrationsSettings.confirmMCPSharing() { return }
        config.update { $0.integrations.shareMCPSignIns.toggle() }
    }

    @objc private func toggleSystemNotifications() {
        announcer.alsoSystemNotifications.toggle()
    }

    @objc private func toggleLoginItem() {
        LoginItem.set(!LoginItem.isEnabled)
    }

    private func showError(_ title: String, _ error: Error) {
        NSLog("ironpet: \(title): \(error)")
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    /// Edit > Paste. Large text and images in the chat become attachments; everything else goes to the first responder.
    @objc func paste(_ sender: Any?) {
        if let window = NSApp.keyWindow as? IronPetPanel, window.attachPaste() { return }
        NSApp.keyWindow?.firstResponder?.tryToPerform(#selector(NSText.paste(_:)), with: sender)
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        if let window = NSApp.keyWindow as? IronPetPanel, window.attachPaste() { return }
        NSApp.keyWindow?.firstResponder?.tryToPerform(#selector(NSTextView.pasteAsPlainText(_:)), with: sender)
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let about = NSMenuItem(title: "About IronPet", action: #selector(showAbout(_:)), keyEquivalent: "")
        about.target = self
        let copy = NSMenuItem(title: "Copy version", action: #selector(copyVersion(_:)), keyEquivalent: "")
        copy.target = self
        appMenu.addItem(about)
        appMenu.addItem(copy)
        let check = NSMenuItem(title: "Check for updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        check.target = self
        appMenu.addItem(check)
        appMenu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: "")
        settings.target = self
        ShortcutKeys.bind(settings, to: "app.settings")
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ironpet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        ShortcutKeys.bind(quit, to: "app.quit")
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        let edit = Self.editItems()
        // The selector is the same as NSText's `paste:`, so without an explicit target the text view would win.
        for item in edit where item.action == #selector(AppDelegate.paste(_:)) || item.action == #selector(AppDelegate.pasteAsPlainText(_:)) {
            item.target = self
        }
        main.addItem(submenu("Edit", edit))
        main.addItem(submenu("View", TextSizeMenu.makeItems(
            target: self,
            bigger: #selector(makeTextBigger(_:)),
            smaller: #selector(makeTextSmaller(_:)),
            actualSize: #selector(resetTextSize(_:)))))
        let newChat = NSMenuItem(title: "New Chat", action: #selector(newChat(_:)), keyEquivalent: "")
        newChat.target = self
        ShortcutKeys.bind(newChat, to: "app.newChat")
        main.addItem(submenu("Chat", [newChat]))
        // performClose(_:) beeps on the ironpet window, which has no .closable style, so close the key window directly.
        let close = NSMenuItem(title: "Close", action: #selector(closeKeyWindow(_:)), keyEquivalent: "")
        close.target = self
        ShortcutKeys.bind(close, to: "app.close")
        main.addItem(submenu("Window", [close]))
        return main
    }

    /// Key equivalents reach a text field only through the main menu, so without these items ⌘Z, ⌘X, ⌘C,
    /// ⌘A and friends did nothing in the chat. The actions go to the first responder. AppKit adds
    /// "Start Dictation" and "Emoji & Symbols" to a menu titled "Edit" by itself.
    private static func editItems() -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ id: String?) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            if let id { ShortcutKeys.bind(item, to: id) }
            return item
        }
        return [
            item("Undo", Selector(("undo:")), "app.undo"),
            item("Redo", Selector(("redo:")), "app.redo"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "app.cut"),
            item("Copy", #selector(NSText.copy(_:)), "app.copy"),
            item("Paste", #selector(AppDelegate.paste(_:)), "app.paste"),
            item("Paste and Match Style", #selector(AppDelegate.pasteAsPlainText(_:)), "app.pasteMatchStyle"),
            item("Delete", #selector(NSText.delete(_:)), nil),
            item("Select All", #selector(NSText.selectAll(_:)), "app.selectAll"),
        ]
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Gives the menus the keys the catalogue holds now. Only the items whose keys differ are touched, so the menu bar is not rebuilt.
    private func syncMenuShortcuts() {
        if let menu = NSApp.mainMenu { ShortcutKeys.sync(menu) }
    }

    @objc private func closeKeyWindow(_ sender: Any?) {
        NSApp.keyWindow?.close()
    }

    @objc private func newChat(_ sender: Any?) {
        chat.newChat(reason: "menu New chat")
        showChat()
    }

    @objc func makeTextBigger(_ sender: Any?) {
        TextSizeMenu.increase()
    }

    @objc func makeTextSmaller(_ sender: Any?) {
        TextSizeMenu.decrease()
    }

    @objc func resetTextSize(_ sender: Any?) {
        TextSizeMenu.reset()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(makeTextBigger(_:)): return TextSizeMenu.canIncrease()
        case #selector(makeTextSmaller(_:)): return TextSizeMenu.canDecrease()
        case #selector(resetTextSize(_:)): return TextSizeMenu.canReset()
        case #selector(startMeeting), #selector(startRoomMeeting): return !meeting.isBusy
        case #selector(checkForUpdates(_:)): return updates.canCheck
        default: return true
        }
    }
}
