import IronPetKit
import SwiftUI

@main
struct IronPetRemoteApp: App {
    @State private var model: AppModel

    init() {
        let store = KeychainCredentialStore()
        #if DEBUG
        // UI tests start from an unpaired app.
        if ProcessInfo.processInfo.arguments.contains("--reset-credentials") {
            store.deleteAll()
            FileOutboxStore.removeAll()
            // The voice button keeps its mode between launches, so a test that switched it must not leak into the next one.
            UserDefaults.standard.removeObject(forKey: VoiceButtonMode.defaultsKey)
            // Tests that reset the pairing want the pairing screen. `--reset-mode` brings back the first-launch choice.
            UserDefaults.standard.removeObject(forKey: UsageModeStore.defaultsKey)
            if !ProcessInfo.processInfo.arguments.contains("--reset-mode") { UsageModeStore().mode = .remote }
            // A standalone phone's setup and keys start empty too.
            for key in [StandaloneSettings.routingKey, StandaloneSettings.progressKey, StandaloneSettings.answersKey, StandaloneSettings.petKey, StandaloneSettings.petNameKey] { UserDefaults.standard.removeObject(forKey: key) }
            for provider in AgentProvider.allCases { KeychainAgentKeyStore().removeKey(for: provider) }
            UserDefaults.standard.removeObject(forKey: PhoneVoiceSettingsStore.key)
            StandaloneAgentModel.removeFiles()
        }
        #endif
        _model = State(initialValue: AppModel(store: store))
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
                RootView(model: model).preferredColorScheme(Self.forcedScheme)
            }
            #else
            RootView(model: model).preferredColorScheme(Self.forcedScheme)
            #endif
        }
    }
}

struct RootView: View {
    let model: AppModel

    var body: some View {
        switch model.phase {
        case .choosing:
            ModeChoiceView(app: model)
        case .standalone:
            StandaloneRoot(model: model)
        case .unpaired:
            PairingView(model: model)
                .sheet(item: Binding(get: { model.problem }, set: { model.problem = $0 })) { problem in
                    ProblemSheet(problem: problem) { model.problem = nil }
                }
        case .paired(let device):
            // A new token means a new client and a new socket, so the identity follows the token.
            MainTabs(model: model, backend: .paired(device)).id(device.token)
        case .demo:
            if let demo = model.demo { MainTabs(model: model, backend: .demo(demo)).id(demo.host) }
        }
    }
}

struct MainTabs: View {
    let model: AppModel
    @State private var tab: AppTab = .pet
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
    @State private var phoneAgent: PhoneAgentModel
    @State private var dashboards: DashboardsModel
    @State private var voice: VoiceModel
    @State private var morePath: [MoreDestination] = []
    private let client: IronPetClient
    private let events: SharedEventSource
    private let isDemo: Bool

    init(model: AppModel, backend: TabsBackend) {
        self.model = model
        let client = backend.client
        self.client = client
        let events = backend.events
        self.events = events
        isDemo = backend.isDemo
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        let network = Self.makeNetwork()
        network.onPathReturned = { [events] in events.reconnectNow() }
        _network = State(initialValue: network)
        _inbox = State(initialValue: InboxModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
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
        _memory = State(initialValue: MemoryModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _alerts = State(initialValue: AlertsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _automations = State(initialValue: AutomationsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _meetings = State(initialValue: MeetingsModel(client: client, events: events, gate: TranscriptGate(authenticator: backend.authenticator), network: network, onUnauthorized: unauthorized))
        let recorder = MeetingRecorder(queue: backend.recordings)
        let uploads = MeetingUploadsModel(queue: backend.uploads, transport: client, recordings: backend.recordings, recordingTransport: client)
        // Each finished chunk goes to the Mac while the recording runs.
        recorder.onChunk = { [weak uploads] in uploads?.kick() }
        _meetingUploads = State(initialValue: uploads)
        _meetingRecorder = State(initialValue: recorder)
        _screen = State(initialValue: ScreenModel(client: client, events: events, gate: TranscriptGate(authenticator: backend.authenticator, reason: "Show screen text"),
                                                  network: network, onUnauthorized: unauthorized))
        _phoneSettings = State(initialValue: PhoneSettingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _phoneAgent = State(initialValue: backend.makePhoneAgent(network: network, onUnauthorized: unauthorized))
        _dashboards = State(initialValue: DashboardsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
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
            ChatView(model: chats.current, backgroundID: pet.backgroundID, backgroundImage: pet.backgroundImage,
                     avatar: chats.currentRecord.map { $0.isDefault } ?? true ? PetAvatar.face(of: pet.atlas) : nil,
                     petName: chats.currentRecord.flatMap { $0.isDefault ? nil : $0.displayName } ?? pet.pet?.name ?? "", agents: chats)
                .id(chats.current.agentId ?? defaultAgentID)
                .tabItem { Label("Chat", systemImage: AppTab.chat.symbol) }.badge(chats.waitingCount).tag(AppTab.chat)
            InboxView(model: inbox, onShowChat: { tab = .chat })
                .tabItem { Label("Inbox", systemImage: AppTab.tasks.symbol) }.tag(AppTab.tasks)
            if tracksAgents {
                AgentsView(model: agents)
                    .tabItem { Label("Agents", systemImage: AppTab.agents.symbol) }.tag(AppTab.agents)
            }
            MoreView(dashboards: dashboards, makeDashboard: makeDashboardModel, alerts: alerts, automations: automations, meetings: meetings, uploads: meetingUploads, recorder: meetingRecorder, memory: memory, screen: screen, settings: phoneSettings, phoneAgent: phoneAgent, switchToStandalone: { model.choose(.standalone) }, path: $morePath)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }.badge(alerts.alerts.count + automations.automations.filter(\.waitsForApproval).count + dashboards.badge)
                .tag(AppTab.more)
        }
        .themedTabBar()
        .environment(\.exitDemo, isDemo ? { [model] in model.exitDemo() } : nil)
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
        .task { if !isDemo { network.startPathMonitor(); RecordingLaunch.shared.recorder = meetingRecorder }; phoneSettings.start(); alerts.start(); dashboards.start(); chat.start(); chats.start(); pet.start(); automations.start(); phoneAgent.start(); startMeetingUploads(); voice.onTranscript = { [chat] text, mode in if mode == .draft { chat.insertDictation(text) } }; voice.onSend = { [chat] in chat.voiceEvent($0) }; chat.resendVoice = { [voice] in await voice.resend($0) }; chat.transcribeSaved = { [voice] in await voice.transcribeSaved($0, $1) }; voice.hasComposerContent = { [chat] in chat.hasComposerContent }; voice.hasEarlierMessages = { [chat] in chat.hasEarlierMessages }; chat.isVoiceMode = { [voice] in voice.voiceModeOn } }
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
        .onChange(of: tab) { _, next in if next == .chat { Task { await pet.reloadPet(applyMood: false); await chats.refresh() } } }
        // Leaving the tabs (unpair or a 401) must close the socket, which otherwise keeps reconnecting with the old token.
        .onDisappear { [network, inbox, pet, chat, chats, today, agents, alerts, automations, meetings, meetingUploads, memory, screen, phoneSettings, phoneAgent, dashboards, voice] in
            meetingUploads.stop()
            voice.stop()
            if !isDemo { RecordingLaunch.shared.recorder = nil }
            network.stopPathMonitor()
            inbox.stop(); pet.stop(); chat.stop(); chats.stop(); today.stop(); agents.stop(); alerts.stop(); automations.stop(); meetings.stop(); memory.stop(); screen.stop(); phoneSettings.stop(); phoneAgent.stop(); dashboards.stop()
            meetings.gate.lock()
            screen.gate.lock()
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
