import IronPetKit
import SwiftUI

@main
struct IronPetRemoteApp: App {
    @State private var model: AppModel
    /// Made here and not in `RootView`, so a request that starts the app in the background finds the phone's recorder with no view.
    @State private var phone: PhoneCore

    init() {
        let store = KeychainCredentialStore()
        #if DEBUG
        // UI tests start from an unpaired app.
        if ProcessInfo.processInfo.arguments.contains("--reset-credentials") {
            store.deleteAll()
            FileOutboxStore.removeAll()
            // The voice button keeps its mode between launches, so a test that switched it must not leak into the next one.
            UserDefaults.standard.removeObject(forKey: VoiceButtonMode.defaultsKey)
            // The phone's own setup, data and keys start empty too.
            for key in [StandaloneSettings.routingKey, StandaloneSettings.progressKey, StandaloneSettings.answersKey, StandaloneSettings.petKey, StandaloneSettings.petNameKey] { UserDefaults.standard.removeObject(forKey: key) }
            for provider in AgentProvider.allCases { KeychainAgentKeyStore().removeKey(for: provider) }
            UserDefaults.standard.removeObject(forKey: PhoneVoiceSettingsStore.key)
            StandaloneAgentModel.removeFiles()
            for key in [PhoneAgentSettings.providerKey, PhoneAgentSettings.modelKey, StandaloneSettings.phoneAgentKey] { UserDefaults.standard.removeObject(forKey: key) }
        }
        #endif
        let model = AppModel(store: store)
        let phone = PhoneCore(model: model)
        _model = State(initialValue: model)
        _phone = State(initialValue: phone)
        // The Action button can start a recording in the background, with no tabs. The recorder is the phone's own when the app runs
        // on its own, and the paired Mac's queue otherwise. Neither needs the Mac to answer. The closures read the pairing from the
        // Keychain and hold the model and the phone, so they work before any view exists.
        RecordingLaunch.shared.installFallback(
            credentials: { store.load() },
            isDemo: { model.phase == .demo },
            phone: { phone.agent.meetingsModel.recorder },
            paired: { MeetingRecorder.shared(for: MeetingUploadsModel.defaultRecordings()) })
        // The Action button can start the app in the background, where no view exists. The launch code reads the pairing itself.
        VoiceLaunch.shared.credentials = { store.load() }
    }

    /// UI tests launch in dark mode with `--force-dark`, because the simulator's own appearance switch does not apply on every runner.
    private static var forcedScheme: ColorScheme? {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--force-dark") ? .dark : nil
        #else
        nil
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-devices") {
                DevicesPreview().preferredColorScheme(Self.forcedScheme)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-sessions") {
                SessionsPreview().preferredColorScheme(Self.forcedScheme)
            } else {
                RootView(model: model, phone: phone).preferredColorScheme(Self.forcedScheme)
            }
            #else
            RootView(model: model, phone: phone).preferredColorScheme(Self.forcedScheme)
            #endif
        }
    }
}

struct RootView: View {
    let model: AppModel
    /// The agent on the phone, its sync and its voice. One for the app, so the phone's sessions and data are the same behind every tab.
    let phone: PhoneCore
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, phone: PhoneCore) {
        self.model = model
        self.phone = phone
    }

    var body: some View {
        Group {
            switch model.phase {
            case .unpaired:
                LocalTabs(model: model, phone: phone)
                    .sheet(item: Binding(get: { model.problem }, set: { model.problem = $0 })) { problem in
                        ProblemSheet(problem: problem) { model.problem = nil }
                    }
            case .paired(let device):
                // A new token means a new client and a new socket, so the identity follows the token.
                MainTabs(model: model, backend: .paired(device), phone: phone).id(device.token)
            case .demo:
                if let demo = model.demo { MainTabs(model: model, backend: .demo(demo), phone: nil).id(demo.host) }
            }
        }
        // The phone syncs its data with each paired Mac: when the app opens and each time it comes back to the front. The loop also runs
        // every 60 s and shortly after each change made on the phone. The demo's sample Mac syncs nothing.
        // The tool channels follow the same rule, so a Mac reaches the phone's tools only while the app is in front.
        .onAppear {
            phone.sync.start(); phone.toolLinks.start()
            // A launch in the background for the Action button shows the view too. The model load (CoreML compile) would run beside the
            // intent before its Live Activity shows, and the system ends the process (#964). The change to .active loads them later.
            if scenePhase == .active { phone.voice.warmModels() }
        }
        .onDisappear { phone.sync.stop(); phone.toolLinks.stop() }
        // A Mac paired or removed in Settings, or a token renewed, gets its loop started or stopped here.
        .onChange(of: model.syncDevices) { _, devices in phone.sync.follow(devices); phone.toolLinks.follow(devices) }
        .onChange(of: scenePhase) { _, next in
            switch next {
            case .active: phone.sync.start(); phone.toolLinks.start(); phone.voice.warmModels()
            case .background: phone.sync.stop(); phone.toolLinks.stop()
            default: break
            }
        }
    }
}

struct MainTabs: View {
    let model: AppModel
    @State private var tab: AppTab
    @Environment(\.scenePhase) private var scenePhase
    @State private var network: NetworkHealth
    @State private var inbox: InboxModel
    @State private var pet: PetModel
    @State private var chat: ChatModel
    @State private var chats: AgentChatsModel
    @State private var today: TodayModel
    @State private var agents: AgentsModel
    @State private var alerts: AlertsModel
    @State private var automations: AutomationsModel
    @State private var meetings: MeetingsModel
    @State private var meetingUploads: MeetingUploadsModel
    @State private var meetingRecorder: MeetingRecorder
    @State private var memory: MemoryModel
    @State private var screen: ScreenModel
    @State private var phoneSettings: PhoneSettingsModel
    /// True while the Chat tab shows a session that runs on the phone. Otherwise it shows the Mac's chat, as before.
    @State private var phoneChatOpen = false
    @State private var dashboards: DashboardsModel
    @State private var voice: VoiceModel
    @State private var morePath: [MoreDestination] = []
    private let client: IronPetClient
    private let events: SharedEventSource
    private let isDemo: Bool
    private var demoTerminalChannel: (@Sendable () -> any TerminalChannel)? {
        guard isDemo else { return nil }
        return { DemoTerminalChannel() }
    }
    /// The agent on this phone. Nil in the demo, which is a sample Mac and nothing else.
    private let phone: PhoneCore?

    init(model: AppModel, backend: TabsBackend, phone: PhoneCore?) {
        self.model = model
        self.phone = phone
        _tab = State(initialValue: model.lastTab)
        let client = backend.client
        self.client = client
        let events = backend.events
        self.events = events
        isDemo = backend.isDemo
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        let network = Self.makeNetwork()
        network.onPathReturned = { [events] in events.reconnectNow() }
        _network = State(initialValue: network)
        let inbox = InboxModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        // When the Mac does not answer, the Inbox shows the phone's own.
        inbox.local = phone.map { LocalInboxSource(inbox: $0.agent.inbox, database: $0.agent.database) }
        _inbox = State(initialValue: inbox)
        let pet = PetModel(client: client, events: events, cache: AssetCache(directory: backend.assetsDirectory), network: network, onUnauthorized: unauthorized)
        // The Home Screen widget and the Live Activity show the real pet only.
        pet.publishesPresence = !backend.isDemo
        _pet = State(initialValue: pet)
        let chatModel = ChatModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        // Typed messages go over the same socket the events arrive on.
        chatModel.socket = backend.socket
        // Messages typed without a connection wait in a file in the app's own container until the Mac is back.
        if let outbox = backend.outbox { chatModel.useOutbox(outbox) }
        // The chat the phone saw last shows at once, before the Mac answers.
        if let cache = backend.chatCache() { chatModel.useCache(cache) }
        _chat = State(initialValue: chatModel)
        // One chat model per other agent, each with its own cache file. Their messages wait in memory, not in the outbox file.
        let agentChats = AgentChatsModel(client: client, events: events, network: network, main: chatModel, makeChat: { agentId in
            let model = ChatModel(client: client, events: events, network: network, agentId: agentId, onUnauthorized: unauthorized)
            if let cache = backend.chatCache(agentId: agentId) { model.useCache(cache) }
            return model
        }, onUnauthorized: unauthorized)
        _chats = State(initialValue: agentChats)
        _today = State(initialValue: TodayModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _agents = State(initialValue: AgentsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let memory = MemoryModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        memory.local = phone.map { LocalMemorySource(memory: $0.agent.memory) }
        _memory = State(initialValue: memory)
        _alerts = State(initialValue: AlertsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let automationsModel = AutomationsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        automationsModel.local = phone.map { LocalAutomations(database: $0.agent.database) }
        _automations = State(initialValue: automationsModel)
        _meetings = State(initialValue: MeetingsModel(client: client, events: events, gate: TranscriptGate(authenticator: backend.authenticator), network: network, onUnauthorized: unauthorized))
        let recorder = MeetingRecorder.shared(for: backend.recordings)
        let reported = MeetingProcessingReport(transport: client, place: .mac) { [weak recorder] id, stage, final in
            Task { @MainActor in recorder?.processing(id, stage, final: final) }
        }
        let uploads = MeetingUploadsModel(queue: backend.uploads, transport: client, recordings: backend.recordings, recordingTransport: reported)
        // Each finished chunk goes to the Mac while the recording runs.
        recorder.onChunk = { [weak uploads] in uploads?.kick() }
        uploads.onDrained = { [weak recorder] in recorder?.drained() }
        _meetingUploads = State(initialValue: uploads)
        _meetingRecorder = State(initialValue: recorder)
        _screen = State(initialValue: ScreenModel(client: client, events: events, gate: TranscriptGate(authenticator: backend.authenticator, reason: "Show screen text"),
                                                  network: network, onUnauthorized: unauthorized))
        _phoneSettings = State(initialValue: PhoneSettingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let dashboardsModel = DashboardsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        dashboardsModel.local = phone.map { LocalDashboards(database: $0.agent.database) }
        _dashboards = State(initialValue: dashboardsModel)
        _voice = State(initialValue: backend.makeVoice())
    }

    /// Files that wait for the Mac (shared from another app while this one was closed) go out as soon as the tabs show, and again
    /// whenever the connection comes back.
    private func startMeetingUploads() {
        meetingUploads.onConfirmed = { [meetings] in await meetings.refresh() }
        meetingUploads.kick()
        let reconnects = network.reconnects()
        Task { [meetingUploads] in
            for await _ in reconnects { meetingUploads.retryNow() }
        }
    }

    /// The model of one dashboard that is opened. A tap that sent the pet a prompt switches to the Chat tab.
    private func makeDashboardModel(_ id: String) -> DashboardViewModel {
        let viewModel = DashboardViewModel(id: id, client: client, events: events, network: network, onUnauthorized: { [weak app = self.model] in app?.handleUnauthorized() })
        viewModel.local = phone.map { LocalDashboards(database: $0.agent.database) }
        viewModel.openChat = { tab = .chat }
        viewModel.openLink = { UIApplication.shared.open($0) }
        return viewModel
    }

    /// UI tests shorten the wait before the strip shows (`--network-strip-delay 2`) and the wait between tries (`--network-retry-ms 100`).
    private static func makeNetwork() -> NetworkHealth {
        let network = NetworkHealth()
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> Double? { arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } }
        if let seconds = value("--network-strip-delay") { network.stripDelay = .milliseconds(Int(seconds * 1000)) }
        if let millis = value("--network-retry-ms") { network.retryPolicy = RetryPolicy(attempts: 3, base: .milliseconds(Int(millis)), maxDelay: .milliseconds(Int(millis) * 4)) }
        #endif
        return network
    }

    /// Whether the Mac tracks coding agents. Off removes the Agents tab. Reads as on until the Mac has answered.
    private var tracksAgents: Bool { phoneSettings.config?.agents.trackAgents ?? true }

    var body: some View {
        // Above the tabs rather than an inset on them, so every tab's navigation bar starts below the strip.
        VStack(spacing: 0) {
            if isDemo { DemoBanner { model.exitDemo() } }
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            PetView(model: pet, today: today, app: model, client: client, open: open)
                .tabItem { Label("Pet", systemImage: AppTab.pet.symbol) }.tag(AppTab.pet)
            chatTab
                .tabItem { Label("Chat", systemImage: AppTab.chat.symbol) }.badge(chats.waitingCount).tag(AppTab.chat)
            InboxView(model: inbox, memory: memory, onShowChat: { tab = .chat })
                .tabItem { Label("Inbox", systemImage: AppTab.tasks.symbol) }.tag(AppTab.tasks)
            if tracksAgents {
                AgentsView(model: agents)
                    .tabItem { Label("Agents", systemImage: AppTab.agents.symbol) }.tag(AppTab.agents)
            }
            MoreView(dashboards: dashboards, makeDashboard: makeDashboardModel, alerts: alerts, automations: automations, meetings: meetings, uploads: meetingUploads, recorder: meetingRecorder, memory: memory, screen: screen, settings: phoneSettings, phone: phone.map { (model, $0) }, path: $morePath)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }.badge(alerts.alerts.count + automations.automations.filter(\.waitsForApproval).count + dashboards.badge + dashboards.waitingForApproval.count)
                .tag(AppTab.more)
        }
        .themedTabBar()
        .environment(\.openInboxItem, { id in
            inbox.focusItem = id
            tab = .tasks
        })
        .environment(\.exitDemo, isDemo ? { [model] in model.exitDemo() } : nil)
        .environment(\.terminalChannelFactory, demoTerminalChannel)
        .networkStatusStrip(network)
        .sheet(item: Binding(get: { network.problem }, set: { network.problem = $0 })) { problem in
            ProblemSheet(problem: problem) { network.problem = nil }
        }
        .environment(\.macBackground, MacBackground(id: pet.backgroundID, image: pet.backgroundImage))
        .environment(voice)
        // The Mac's accent colour, when it has one. `nil` leaves the app's own tint, the system blue.
        .tint(pet.accent)
        .environment(\.macAccent, pet.accent ?? .accentColor)
        // The alert count and the waiting approvals are on their tabs before the user opens it.
        // The demo has no network to watch, and the Action button's recording control belongs to the real Mac.
        .task { if !isDemo { network.startPathMonitor(); RecordingLaunch.shared.recorder = meetingRecorder }; phoneSettings.start(); alerts.start(); dashboards.start(); chat.start(); chats.start(); pet.start(); automations.start(); startMeetingUploads(); deliverQueuedItems(); voice.onTranscript = { [chat] text, mode in if mode == .draft { chat.insertDictation(text) } }; voice.onSend = { [chat] in chat.voiceEvent($0) }; chat.resendVoice = { [voice] in await voice.resend($0) }; chat.transcribeSaved = { [voice] in await voice.transcribeSaved($0, $1) }; voice.hasComposerContent = { [chat] in chat.hasComposerContent }; voice.hasEarlierMessages = { [chat] in chat.hasEarlierMessages }; voice.replyText = { [chat] id in chat.items.first { $0.id == id }?.text }; chat.isVoiceMode = { [voice] in voice.voiceModeOn } }
        // The five minutes count from the app going to the background, whichever screen is open. Watching only inside the Meetings
        // screen would leave the text unlocked after the person left it and then left the app.
        .onChange(of: scenePhase) { _, phase in
            // The socket was dropped in the background. Reconnect now instead of after the back-off.
            if phase == .active { events.reconnectNow(); meetingUploads.retryNow() }
            meetings.gate.scenePhaseChanged(phase)
            screen.gate.scenePhaseChanged(phase)
        }
        // The tab bar loses Agents when the Mac turns tracking off; leave the tab first so the selection never points at nothing.
        .onChange(of: tracksAgents) { _, tracks in if !tracks, tab == .agents { tab = .pet } }
        // A background changed on the Mac shows when the Chat tab opens.
        .onChange(of: tab) { _, next in model.lastTab = next; if next == .chat { Task { await pet.reloadPet(applyMood: false); await chats.refresh() } } }
        // Leaving the tabs (unpair or a 401) must close the socket, which otherwise keeps reconnecting with the old token.
        .onDisappear { [network, inbox, pet, chat, chats, today, agents, alerts, automations, meetings, meetingUploads, memory, screen, phoneSettings, dashboards, voice] in
            meetingUploads.stop()
            voice.stop()
            if !isDemo { RecordingLaunch.shared.recorder = nil }
            network.stopPathMonitor()
            inbox.stop(); pet.stop(); chat.stop(); chats.stop(); today.stop(); agents.stop(); alerts.stop(); automations.stop(); meetings.stop(); memory.stop(); screen.stop(); phoneSettings.stop(); dashboards.stop()
            meetings.gate.lock()
            screen.gate.lock()
        }
    }

    /// The Chat tab: the Mac's chat, or a session that runs on the phone. The Chats list of either one opens the other.
    @ViewBuilder private var chatTab: some View {
        if let phone, phoneChatOpen {
            StandaloneContent(agent: phone.agent, voice: phone.voice, sync: phone.sync, openSettings: { openSettings() },
                              macChat: PhoneMacChatLink(open: { phoneChatOpen = false }, newChat: { phoneChatOpen = false; _ = await chat.newChat() }))
        } else {
            ChatView(model: chats.current,
                     avatar: chats.currentRecord.map { $0.isDefault } ?? true ? PetAvatar.face(of: pet.atlas) : nil,
                     petName: chats.currentRecord.flatMap { $0.isDefault ? nil : $0.displayName } ?? pet.pet?.name ?? "", agents: chats,
                     phoneSessions: phone.flatMap { $0.agent.phoneAgentEnabled ? newChatHooks(phone: $0) : nil })
                .id(chats.current.agentId ?? defaultAgentID)
        }
    }

    /// What the Chats list needs while the phone agent is on: the phone's sessions, and where a new chat can run. A computer's agents
    /// are offered while it answers. With one choice a new chat starts there without asking.
    private func newChatHooks(phone: PhoneCore) -> PhoneSessionsHooks {
        PhoneSessionsHooks(
            sessions: { phone.agent.chats.sessions().filter(\.isLocal) },
            open: { phone.agent.open(sessionID: $0); phoneChatOpen = true },
            choices: {
                let macLabel = RemoteDeviceLabel(name: self.model.device?.displayName ?? "Mac", symbol: SharedSymbols.sourceMac)
                let phoneLabel = RemoteDeviceLabel(name: PhoneDeviceName().current, symbol: SharedSymbols.sourceIPhone)
                let options = NewChatPlan.options(
                    macReachable: network.failingSince == nil, macName: macLabel.name, macChatName: pet.pet?.name ?? "Ghost",
                    macAgents: (chats.showsAgents ? chats.enabled : []).map { NewChatPlan.Agent(id: $0.id, name: $0.displayName) },
                    phoneAgentOn: true, phoneName: phoneLabel.name)
                return options.map { option in
                    NewChatChoice(id: option.id, title: option.title, device: option.target == .phone ? phoneLabel : macLabel, start: {
                        switch option.target {
                        case .macDefault: phoneChatOpen = false; chats.select(nil); _ = await chats.current.newChat()
                        case .macAgent(let id): phoneChatOpen = false; chats.select(id); _ = await chats.current.newChat()
                        case .phone: phone.agent.newConversation(); phoneChatOpen = true
                        }
                    })
                }
            })
    }

    /// Opens Settings, where the phone's key and model are.
    private func openSettings() {
        morePath = [.settings]
        tab = .more
    }

    /// Items the old Phone agent screen queued for the Mac go out when the Mac answers, and again whenever the connection comes back.
    private func deliverQueuedItems() {
        guard !isDemo else { return }
        let reconnects = network.reconnects()
        let remote = ClientInboxRemote(client)
        Task {
            await PhoneInbox(store: FileInboxQueueStore(), remote: remote).flush()
            for await _ in reconnects { await PhoneInbox(store: FileInboxQueueStore(), remote: remote).flush() }
        }
    }

    /// A Today item opens the tab that holds its target. A session opens its detail.
    private func open(_ target: TodayTarget) {
        guard let next = AppTab.tab(for: target), next != .agents || tracksAgents else { return }
        if target.type == .session { agents.pendingDetail = target.id }
        if let destination = MoreDestination.destination(for: target) { morePath = [destination] }
        tab = next
    }
}

#if DEBUG
/// Stands in for the system prompt in UI tests only.
struct AlwaysAllow: DeviceAuthenticating {
    func authenticate(reason: String) async -> Bool { true }
}
#endif
