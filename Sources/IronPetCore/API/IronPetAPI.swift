import Foundation
import IronPetKit

/// The in-process API every client uses: the ironpet window and its views, the MCP endpoint, the `IronPet` CLI, Telegram, and
/// later a remote client. It is the only code that reads or writes the app's stores.
///
/// Conventions, for every area that moves behind it:
/// - One namespace per area, a property on this type (`api.tasks`), that holds the stores it serves and nothing else holds them
///   for a client.
/// - A call takes a `Codable` request value and returns a `Codable` response value, or throws `APIError`. No call returns a
///   store type, an `NSImage` or a closure, so the same call can later cross a network.
/// - Every change a client needs to see is published on `events` by the store that made it.
/// - Views read state through the API and observe the same stores they always did for redraws, but they never call a store.
///   `BoundaryTests` fails when a client file names a store type.
@MainActor
package final class IronPetAPI {
    /// The stores the API serves. Only `IronPetAPI` and the AppKit owners that create them hold these.
    package struct Stores {
        package init(
            tasks: TaskStore,
            automations: AutomationService,
            signals: SignalStore,
            bubbles: BubbleStore,
            notifications: NotificationStore,
            sessions: SessionStore,
            chat: ChatSession,
            meeting: MeetingRecorder,
            meetingLibrary: MeetingLibrary,
            config: ConfigStore,
            speech: SpeechOutput,
            petAssets: PetAssets = UnsupportedPetAssets(),
            files: FileIntake = FolderFileIntake(directory: Paths.attachments),
            usage: UsageStore? = nil,
            permissions: BackgroundPermissions? = nil,
            nodeID: String? = nil,
            agents: AgentRegistry? = nil,
            dashboards: DashboardStore? = nil,
            spawner: ProcessSpawner = UnsupportedProcessSpawner(),
            writingStyle: WritingStyleStore? = nil
        ) {
            self.tasks = tasks
            self.automations = automations
            self.signals = signals
            self.bubbles = bubbles
            self.notifications = notifications
            self.sessions = sessions
            self.chat = chat
            self.meeting = meeting
            self.meetingLibrary = meetingLibrary
            self.config = config
            self.speech = speech
            self.petAssets = petAssets
            self.files = files
            self.usage = usage
            self.permissions = permissions
            self.nodeID = nodeID
            self.agents = agents
            self.dashboards = dashboards
            self.spawner = spawner
            self.writingStyle = writingStyle
        }

        package var tasks: TaskStore
        package var automations: AutomationService
        package var signals: SignalStore
        package var bubbles: BubbleStore
        package var notifications: NotificationStore
        package var sessions: SessionStore
        package var chat: ChatSession
        package var meeting: MeetingRecorder
        package var meetingLibrary: MeetingLibrary
        package var config: ConfigStore
        /// The speaker that reads replies aloud.
        package var speech: SpeechOutput
        /// Where pet sheets and background images live. The Mac target passes its own folders.
        package var petAssets: PetAssets = UnsupportedPetAssets()
        /// Where files a client attaches to the chat land.
        package var files: FileIntake = FolderFileIntake(directory: Paths.attachments)
        package var usage: UsageStore?
        /// Where permission requests from jobs and automation sessions wait for an answer.
        package var permissions: BackgroundPermissions?
        /// This install's node id (`NodeIdentity`), read from the app database. Nil where there is no database to keep one.
        package var nodeID: String?
        /// The `agents` table. Nil where there is no database to keep it, as in a test that opens only one feature's migrations.
        package var agents: AgentRegistry?
        /// The dashboards on disk. Nil keeps them in a folder nothing reads, so a test that builds an API leaves `~/.ironpet` alone.
        package var dashboards: DashboardStore?
        /// Runs the commands a dashboard's `run` capability allows.
        package var spawner: ProcessSpawner = UnsupportedProcessSpawner()
        /// The writing rules. Nil keeps them in a temp file, so a test that builds an API leaves `~/.ironpet` alone.
        package var writingStyle: WritingStyleStore?
    }

    package let events: APIEventBus
    private var petMirror: APIEventBus.Subscription?
    private var dashboardMirror: APIEventBus.Subscription?
    private var notificationsSourcePending = false
    /// Which install this is, and the agent its changes are attributed to.
    package let node: NodeAPI
    package let tasks: TasksAPI
    package let automations: AutomationsAPI
    package let alerts: AlertsAPI
    package let bubbles: BubblesAPI
    package let notifications: NotificationsAPI
    /// The coding-agent sessions Ghost watches. Not the agent records: those are `agentRecords`.
    package let agents: AgentsAPI
    /// The agents as records, with agent 1 the chat agent. Nil where there is no database to keep them.
    package let agentRecords: AgentRecordsAPI?
    private var alertLog: AlertLog?
    private var todayLog: TodayLog?
    /// The live Needs you list at the top of the Inbox: agents that wait for the user and the user's pull requests that wait. Mac app only for now: not in `session.hello`.
    package let needsYou: NeedsYouAPI
    /// Agent 1's chat, the one the Mac window and Telegram always used. `chats` finds any other agent's.
    package let chat: ChatAPI
    /// The chat of every running agent, by agent id.
    package let chats: AgentChats
    private let backgroundPermissions: BackgroundPermissions?

    /// Asks the user about the app tools `apps_call` runs: on the calling agent's chat, or as a background permission request.
    package func appsApprover() -> AppsApprovals {
        AppsApprovals(chats: { [chats] in chats.session(for: $0) }, background: { [backgroundPermissions] in backgroundPermissions })
    }
    /// The chat sessions of every device and the one each device has open (sync step 4).
    package let chatSessions = ChatSessionsAPI()
    package let meetings: MeetingsAPI
    package let settings: SettingsAPI
    /// The prompts ironpet sends on its own, for Settings → Prompts. Mac app only for now: not in `session.hello`.
    package let prompts: PromptsAPI
    package let voice: VoiceAPI
    /// The saved API keys and which feature uses which, for Settings → API keys and every key drop-down. `AppDelegate` sets the Mac one.
    package var apiKeys = APIKeys.unsupported
    /// The writing rules reply drafts follow, for Settings → Writing style and learning. Mac app only for now: not in `session.hello`.
    package let writingStyle: WritingStyleAPI
    package let today: TodayAPI
    /// The weekly review and the Time view.
    package let review = ReviewAPI()
    package private(set) var usage: UsageAPI?
    /// Set once screen capture, desktop control and the assistant tools exist. Until then a client gets `unavailable`.
    package private(set) var screen: ScreenAPI?
    package private(set) var desktop: DesktopAPI?
    /// The voice agent's runner on this computer. Nil on a host that has no Mac engine.
    package private(set) var desktopAgent: DesktopAgentAPI?
    /// Settings → Permissions. Set once the platform has a permission probe.
    package private(set) var permissions: PermissionsAPI?
    /// Settings → Connect apps → This Mac. Set once the platform has a Calendar and Reminders store.
    package private(set) var deviceApps: DeviceAppsAPI?
    /// The desktop actions agents took, newest first, for Settings, Screen, Recent actions. The Mac app sets it from its activity log.
    package var desktopLog: (@MainActor () -> [ActivityEvent])?
    /// The daily journal. Set once the app has opened its database.
    package private(set) var journal: JournalAPI?
    /// The Telegram bridge, when the app runs one. A desktop app reads and sets it through the host's `/v1/settings/telegram` routes.
    package private(set) var telegram: TelegramBridge?
    /// The on-device speech models, on a host that can run them.
    package private(set) var speechModels: (any SpeechModelsControl)?
    /// The agent models, built-in agent and pet drawing the first-run screens use, on a host that can do them.
    package private(set) var onboardingHost: (any OnboardingHostControl)?
    /// Claude Code's download and account, the ChatGPT account and the installed agents, behind `/v1/settings/agent-setup`, on a host that runs agents.
    package private(set) var agentSetup: (any AgentSetupControl)?
    /// The icon of an installed app as PNG bytes, by bundle id. Only a host that can look an app up sets it: the Mac does, from the app
    /// bundle. Without it the Timeline's app icons are not served and a client draws initials.
    package var appIcons: (@MainActor (String) -> Data?)?
    package private(set) var assistant: AssistantAPI?
    package private(set) var memory: MemoryAPI?
    /// The change log exchange with a paired phone. Set once the app has opened its database. Remote routes only: not in `session.hello`.
    package private(set) var sync: SyncAPI?
    /// Which Mac runs the background jobs. Set by the app with the database.
    package private(set) var jobHost: JobHostAPI?
    private var processingHost: MeetingProcessingHost?
    private var processingJob: RepeatingJob?
    private var processingRunning = false
    /// The sync loops to the Macs this Mac paired to. Set by the app after `attach(sync:)`.
    package private(set) var syncClients: SyncClients?
    package let pet: PetAPI
    /// User-defined dashboards: a manifest and a script each, with their own storage.
    package let dashboards: DashboardsAPI
    /// The clients connected now, and the handshake that opens a session.
    package let session: SessionAPI
    package var clients: ClientRegistry { session.clients }

    package init(stores: Stores, events: APIEventBus? = nil, clients: ClientRegistry? = nil) {
        let events = events ?? APIEventBus()
        self.events = events
        let registry = clients ?? ClientRegistry()
        var served: () -> [String] = { [] }
        node = NodeAPI(nodeID: stores.nodeID)
        session = SessionAPI(clients: registry, events: events, node: node.info()) { served() }
        stores.tasks.events = events
        stores.automations.store.events = events
        stores.automations.registry = stores.agents
        tasks = TasksAPI(store: stores.tasks)
        automations = AutomationsAPI(service: stores.automations)
        stores.signals.events = events
        stores.bubbles.events = events
        alerts = AlertsAPI(store: stores.signals)
        bubbles = BubblesAPI(store: stores.bubbles)
        stores.notifications.events = events
        let automationList = automations
        stores.notifications.owner = { automationList.owner(of: $0).map { AgentID($0) } }
        notifications = NotificationsAPI(store: stores.notifications)
        stores.sessions.events = events
        agents = AgentsAPI(store: stores.sessions)
        agents.registry = stores.agents
        let watchedAgents = agents
        needsYou = NeedsYouAPI(provider: NeedsYouProvider(spawner: stores.spawner), sessions: { watchedAgents.sessions },
                               sessionChanges: watchedAgents.changes)
        needsYou.focusSession = { try? watchedAgents.focus($0) }
        agentRecords = stores.agents.map { AgentRecordsAPI(registry: $0) }
        agentRecords?.ownedEnabledAutomations = { [automations] id in
            automations.list().filter { $0.enabled && $0.ownerAgentID == id }.count
        }
        stores.chat.events = events
        chat = ChatAPI(session: stores.chat, files: stores.files)
        chat.registry = stores.agents
        chats = AgentChats(defaultChat: chat, registry: stores.agents)
        chat.chatFor = { [chats] in try chats.api(for: $0) }
        chats.events = events
        chat.background = stores.permissions
        backgroundPermissions = stores.permissions
        alerts.permissions = stores.permissions
        stores.meeting.events = events
        stores.meetingLibrary.events = events
        stores.config.events = events
        settings = SettingsAPI(store: stores.config)
        prompts = PromptsAPI()
        writingStyle = WritingStyleAPI(store: stores.writingStyle ?? WritingStyleStore())
        pet = PetAPI(settings: settings, assets: stores.petAssets)
        voice = VoiceAPI(speech: stores.speech, settings: settings)
        pet.events = events
        today = TodayAPI(sessions: stores.sessions, signals: stores.signals)
        if let usageStore = stores.usage {
            usage = UsageAPI(store: usageStore)
            if usageStore === UsageStore.shared { UsageAPI.live = usage }
        }
        if stores.config === ConfigStore.shared { PetAPI.live = pet }
        // Tests build their own API over a memory-only config and must not replace the app's.
        if stores.config === ConfigStore.shared { SettingsAPI.live = settings }
        meetings = MeetingsAPI(recorder: stores.meeting, library: stores.meetingLibrary)
        if let agentRecords {
            // `settings.changed` comes after the change, so the pet's new name and sprite are in the config by now.
            let config = stores.config
            petMirror = events.subscribe { [weak agentRecords] event in
                guard event.kind == .settingsChanged else { return }
                agentRecords?.mirror(pet: config.config.pet)
            }
            if stores.config === ConfigStore.shared { AgentRegistry.live = agentRecords.registry }
        }
        let dashboardStore = stores.dashboards ?? DashboardStore(
            paths: DashboardPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboards-\(UUID().uuidString)")), watch: false)
        dashboardStore.events = events
        let inboxAPI = tasks, alertsAPI = alerts, agentsAPI = agents, chatAPI = chat, notificationsAPI = notifications
        let dashboardsAPI = DashboardsAPI(store: dashboardStore, sources: DashboardsAPI.Sources(
            inbox: { inboxAPI.suggestions.map(DashboardSnapshots.inbox) },
            alerts: { alertsAPI.alerts.map(DashboardSnapshots.alert) },
            agents: { agentsAPI.sessions.map(DashboardSnapshots.agent) },
            // A dashboard's buttons are pressed by the user.
            inboxDone: { try inboxAPI.done($0, agent: nil) },
            inboxRemove: { try inboxAPI.remove(RemoveSuggestionRequest(id: $0, note: "removed from a dashboard"), agent: nil) },
            change: { op, id, fields in
                // Each goes through the API the native views call, so it syncs and logs like their change.
                switch op {
                case "inboxAdd":
                    let item = try inboxAPI.add(title: fields["title"] as? String ?? "", notes: fields["notes"] as? String ?? "",
                                                due: fields["due"] as? String, labels: fields["labels"] as? [String] ?? [])
                    return DashboardSnapshots.inbox(item)
                case "inboxEdit":
                    guard let item = inboxAPI.suggestions.first(where: { $0.id == id }) else { throw APIError.notFound("no inbox item \(id)") }
                    // The fields the script leaves out keep the item's own values.
                    let edited = try inboxAPI.edit(EditSuggestionRequest(
                        id: id, title: fields["title"] as? String ?? item.title, notes: fields["notes"] as? String ?? item.notes,
                        due: (fields["due"] as? String) ?? item.due, labels: fields["labels"] as? [String] ?? item.labels), agent: nil)
                    return DashboardSnapshots.inbox(edited)
                case "alertDismiss": try alertsAPI.dismiss(id)
                case "notificationRead": notificationsAPI.markShownRead(id)
                case "agentFocus": try agentsAPI.focus(id)
                case "agentAcknowledge": try agentsAPI.acknowledge(id)
                default: throw APIError.invalid("unknown change \(op)")
                }
                return true
            },
            prompt: { text, dashboard in
                let result = try await chatAPI.send(SendChatRequest(text: text, origin: ChatOrigin(client: ChatOrigin.dashboardClient, ref: dashboard)))
                if result.outcome == .ignored { throw APIError.failed("the chat did not take the message") }
            },
            spawner: stores.spawner))
        dashboards = dashboardsAPI
        // These read the facades that are attached later, so they go through `self` once it is complete.
        dashboardsAPI.sources.read = { [weak self] name in self?.dashboardRead(name) ?? [] }
        dashboardsAPI.sources.search = { [weak self] name, query in self?.dashboardSearch(name, query) ?? [] }
        stores.automations.dashboards = dashboardsAPI
        // What a script reads can change without the dashboard changing, so the sidebar numbers follow these too.
        dashboardMirror = events.subscribe { [weak dashboardsAPI, weak self] event in
            switch event.kind {
            case .suggestionsChanged: dashboardsAPI?.sourceChanged("inbox")
            case .alertsChanged: dashboardsAPI?.sourceChanged("alerts")
            case .agentsChanged: dashboardsAPI?.sourceChanged("agents")
            case .notificationsChanged: self?.notificationsChangedForDashboards()
            case .automationsChanged: dashboardsAPI?.sourceChanged("automations")
            case .meetingsChanged: dashboardsAPI?.sourceChanged("meetings"); self?.todayLog?.touch()
            default: break
            }
        }
        served = { [unowned self] in self.servedFacades }
    }

    /// Tells the dashboards that read notifications, once for a burst. A hundred notifications added in one run loop turn make one
    /// change, which runs in a later turn and sees all of them.
    private func notificationsChangedForDashboards() {
        guard !notificationsSourcePending else { return }
        notificationsSourcePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            notificationsSourcePending = false
            dashboards.sourceChanged("notifications")
        }
    }

    /// What `ironpet.notifications()`, `journal()`, `time()`, `automations()` and `meetings()` give a dashboard script, newest first.
    private func dashboardRead(_ name: String) -> Any {
        let limit = DashboardSnapshots.maxItems
        switch name {
        case "notifications": return notifications.newest.prefix(limit).map(DashboardSnapshots.notification)
        case "journal": return (journal?.days() ?? []).prefix(limit).map(DashboardSnapshots.journal)
        case "time": return DashboardSnapshots.time(today: review.timeToday(), week: review.timeThisWeek())
        case "automations": return automations.list().prefix(limit).map(DashboardSnapshots.automation)
        case "meetings": return meetings.infos().prefix(limit).map(DashboardSnapshots.meeting)
        default: return []
        }
    }

    /// What `ironpet.memorySearch(query)` and `screenSearch(query)` give a dashboard script.
    private func dashboardSearch(_ name: String, _ query: String) -> Any {
        switch name {
        case "memory": return (memory?.search(query, limit: 20) ?? []).map(DashboardSnapshots.memoryHit)
        case "screen": return (screen?.searchBlocking(query, limit: 20) ?? []).map(DashboardSnapshots.screenHit)
        default: return []
        }
    }

    /// The facades `session.hello` reports: the ones a client can call now. `memory` and `screen` join once they are attached.
    private var servedFacades: [String] {
        var names = ["agents", "alerts", "automations", "bubbles", "chat", "dashboards", "meetings", "node", "notifications", "inbox", "session", "settings", "today"]
        if agentRecords != nil { names.append("agentrecords") }
        if memory != nil { names.append("memory") }
        if screen != nil { names.append("screen") }
        return names.sorted()
    }

    /// The chat of an agent: agent 1 for nil or empty. An id no agent has is `notFound`, and an agent that is not running is `unavailable`.
    package func chat(for agentId: String?) throws -> ChatAPI { try chats.api(for: agentId) }

    package func attach(capture control: CaptureControl) {
        screen = ScreenAPI(control: control)
        writingStyle.sentScopes = { [weak control] in control?.sentScopes() ?? [] }
        writingStyle.replyRuns = { [weak control] in control?.replyRuns() ?? [] }
    }

    package func attach(permissionsFrom platform: Platform) {
        permissions = PermissionsAPI(probe: platform.permissions, opener: platform.opener, appInfo: platform.appInfo)
    }

    package func attach(deviceApps api: DeviceAppsAPI) { deviceApps = api }

    package func attach(journal api: JournalAPI) { journal = api }

    package func attach(telegram bridge: TelegramBridge) { telegram = bridge }

    package func attach(speechModels control: any SpeechModelsControl) { speechModels = control }
    package func attach(onboardingHost control: any OnboardingHostControl) { onboardingHost = control }
    package func attach(agentSetup control: any AgentSetupControl) { agentSetup = control }

    package func attach(desktopAgent runner: DesktopAgentRunner) { desktopAgent = DesktopAgentAPI(runner: runner, events: events, settings: settings) }

    package func attach(desktop service: DesktopService) { desktop = DesktopAPI(service: service, settings: settings) }

    package func attach(assistant context: AssistantContext) { assistant = AssistantAPI(context: context) }

    /// After a push the inbox, notifications and agents read their tables again; memory reads its tables on every call. Automations
    /// and dashboards write what came in into their files, here at launch too, for a push whose files were not written before the app quit.
    /// A push that brought new changes also gives every sync loop of this Mac a run, so a change a phone or a Mac sent here goes on to
    /// the Macs this one paired to.
    package func attach(sync database: Database) {
        let sync = SyncAPI(database: database)
        sync.applied = { [weak self] in
            self?.syncedChanges()
            self?.syncClients?.syncAll()
        }
        self.sync = sync
        applySyncedFiles()
    }

    /// The alert log closes the alerts a paired phone dismissed once a sync applied its deletes, through the same call as a dismissal from
    /// the phone's live screen, so a permission alert still refuses its request.
    package func attach(alertLog log: AlertLog) {
        log.dismiss = { [weak self] id in try? self?.alerts.dismiss(id) }
        alertLog = log
    }

    /// The Today log rebuilds the brief and the recap when a meeting changes, which `TodayAPI.changes` does not cover.
    package func attach(todayLog log: TodayLog) { todayLog = log }

    /// The job host is a synced setting, so the app attaches it with the database.
    package func attach(jobHost database: Database, thisName: @escaping () -> String) {
        jobHost = JobHostAPI(database: database, thisName: thisName)
    }

    /// Whether this Mac runs the background jobs (inbox scan and review, memory digest, journal, writing style learning). True until
    /// the app has attached the job host, so a host without sync runs them.
    package var runsJobs: Bool { jobHost?.runsJobs ?? true }

    /// Makes the transcript and summary of the meetings designated to this Mac (`MeetingProcessing`, step 7e): the ones a phone left to
    /// the job host and the ones another Mac recorded while this Mac is the host, from the audio sync delivered. A pass runs after each
    /// sync that applied changes and every minute, since the audio arrives after the records. Needs `attach(sync:)`'s database.
    package func attach(meetingProcessing database: Database, decode: @escaping @Sendable (URL) throws -> [Float]) {
        let node = NodeIdentity.nodeID(in: database)
        processingHost = meetings.processing(decode: decode).host(
            database: database, node: { node }, jobHost: { JobHost.hostNode(database, thisNode: node) })
        processingJob?.stop()
        processingJob = RepeatingJob(BackgroundJobs.meetingProcessing) { [weak self] in self?.runMeetingProcessing() }
        processingJob?.start()
        runMeetingProcessing()
    }

    /// One pass over the meetings designated to this Mac. A pass that is still running makes this call a no-op.
    package func runMeetingProcessing() {
        guard let host = processingHost, !processingRunning else { return }
        processingRunning = true
        meetings.isProcessing = true
        Task { [weak self] in
            await host.runPending()
            self?.processingRunning = false
            self?.meetings.isProcessing = false
        }
    }

    /// Starts the loops to the Macs this Mac paired to. A pull that brought new changes reloads the stores as a push does.
    /// The chat windows read the devices that run their sessions, and chat with a reachable Mac through these clients (sync step 4c).
    /// `deviceName` is this Mac's name as paired devices see it.
    package func attach(syncClients secrets: any SecretStore, database: Database,
                        deviceName: @escaping @MainActor () -> String = { ProcessInfo.processInfo.hostName },
                        audioEncoder: (any MeetingAudioEncoding)? = nil) {
        syncClients?.stop()
        let clients = SyncClients(database: database, secrets: secrets, reload: { [weak self] in self?.syncedChanges() })
        // The audio of meetings follows their records, in a pass of each loop that runs after the records synced.
        meetings.audio.encoder = audioEncoder
        meetings.settingsDatabase = database
        let audioSync = MeetingAudioSync(storage: meetings.audio)
        // Read at each pass, so a limit another device set reaches the next fetch.
        audioSync.limit = { [weak database] in database.map { KeepRecordings.current(in: $0).maxAge } ?? nil }
        clients.audio = audioSync
        syncClients = clients
        ChatDevices.shared = ChatDevices(database: database, clients: clients, thisName: deviceName)
        clients.start()
    }

    /// Changes from another node were applied: the stores read their tables again.
    package func syncedChanges() {
        alertLog?.applyDismissals()
        automations.syncedInboxItemsArrived(tasks.reloadSynced())
        // A limit another device set applies to this Mac's audio.
        meetings.forgetKeepRecordings()
        meetings.removeExpiredAudio()
        notifications.reload()
        VoiceVocabulary.shared.wordList.reload()
        agentRecords?.registry.changes.send()
        agentRecords?.adoptSyncedPet(into: settings)
        applySyncedFiles()
        runMeetingProcessing()
    }

    /// Chat threads of other devices are written on the log's queue, and the open chats read their history again afterwards. A chat
    /// that shows one of those threads takes its new messages.
    private func applySyncedFiles() {
        automations.applySynced()
        dashboards.store.scheduleSynced()
        meetings.applySynced()
        ThreadStore.scheduleSynced { [weak self] changed in
            guard let self else { return }
            for agent in chats.runningAgents {
                guard let session = chats.session(for: agent) else { continue }
                if !session.isLocalThread, let id = session.threadID, changed.contains(id), let thread = ThreadStore.tail(id) {
                    session.threadSaved(thread)
                } else {
                    session.refreshHistory()
                }
            }
        }
    }

    /// `services` is asked each time a `memory_*` tool runs, since it names the chat that is open then.
    /// Resolves record ids for `get`. Attached by the app, which owns the database.
    package private(set) var records: RecordResolver?

    /// Opens the record ids on the app's database: the resolver `get` uses, and the id source of meetings and chats.
    package func attach(records refs: RecordRefs) {
        meetings.records = refs
        chat.records = refs
        chats.setRecords(refs)
        records = RecordResolver(refs: refs, readers: RecordReaders.make(
            screen: { [weak self] in self?.screen },
            notifications: { [weak self] in self?.notifications },
            meetings: { [weak self] in self?.meetings },
            chat: { [weak self] in self?.chat },
            memory: { [weak self] in self?.memory },
            automations: { [weak self] in self?.automations },
            tasks: { [weak self] in self?.tasks }))
    }

    package func attach(memory services: @escaping () -> MemoryMCP.Services?) {
        let api = MemoryAPI(services: services)
        memory = api
        MemoryAPI.live = api
        tasks.linkablePages = { [weak api] in api?.linkablePages() ?? [] }
    }
}
