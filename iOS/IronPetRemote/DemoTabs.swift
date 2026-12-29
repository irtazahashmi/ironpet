import IronPetKit
import SwiftUI

/// The demo's sample Mac. The live-read models stay only for the demo: a paired or unpaired phone shows `AppTabs`, which reads the phone's data.
struct DemoTabs: View {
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
    @State private var dashboards: DashboardsModel
    @State private var voice: VoiceModel
    @State private var morePath: [MoreDestination] = []
    private let client: IronPetClient
    private let events: SharedEventSource

    init(model: AppModel, demo: DemoMac) {
        self.model = model
        let backend = TabsBackend.demo(demo)
        _tab = State(initialValue: model.lastTab)
        let client = backend.client
        self.client = client
        let events = backend.events
        self.events = events
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        let network = NetworkHealth.configuredForLaunch()
        network.onPathReturned = { [events] in events.reconnectNow() }
        _network = State(initialValue: network)
        _inbox = State(initialValue: InboxModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let pet = PetModel(client: client, events: events, cache: AssetCache(directory: backend.assetsDirectory), network: network, onUnauthorized: unauthorized)
        // The Home Screen widget and the Live Activity show the real pet only.
        pet.publishesPresence = false
        _pet = State(initialValue: pet)
        let chatModel = ChatModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        _chat = State(initialValue: chatModel)
        // One chat model per other agent. Their messages wait in memory.
        let agentChats = AgentChatsModel(client: client, events: events, network: network, main: chatModel, makeChat: { agentId in
            ChatModel(client: client, events: events, network: network, agentId: agentId, onUnauthorized: unauthorized)
        }, onUnauthorized: unauthorized)
        _chats = State(initialValue: agentChats)
        _today = State(initialValue: TodayModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let agentsModel = AgentsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        agentsModel.petName = { [weak pet] in pet?.pet?.name ?? PetDisplayName.unnamed }
        _agents = State(initialValue: agentsModel)
        _memory = State(initialValue: MemoryModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        let alertsModel = AlertsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        alertsModel.petName = { [weak pet] in pet?.pet?.name ?? PetDisplayName.unnamed }
        _alerts = State(initialValue: alertsModel)
        let automationsModel = AutomationsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        automationsModel.petName = { [weak pet] in pet?.pet?.name ?? PetDisplayName.unnamed }
        _automations = State(initialValue: automationsModel)
        let meetingsModel = MeetingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        meetingsModel.petName = { [weak pet] in pet?.pet?.name ?? PetDisplayName.unnamed }
        _meetings = State(initialValue: meetingsModel)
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
        _screen = State(initialValue: ScreenModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _phoneSettings = State(initialValue: PhoneSettingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _dashboards = State(initialValue: DashboardsModel(client: client, events: events, network: network, onUnauthorized: unauthorized))
        _voice = State(initialValue: backend.makeVoice())
    }

    /// Files that wait for the Mac go out as soon as the tabs show, and again whenever the connection comes back.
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

    /// Whether the Mac tracks coding agents. Off removes the Agents tab. Reads as on until the Mac has answered.
    private var tracksAgents: Bool { phoneSettings.config?.agents.trackAgents ?? true }

    var body: some View {
        // Above the tabs rather than an inset on them, so every tab's navigation bar starts below the strip.
        VStack(spacing: 0) {
            DemoBanner { model.exitDemo() }
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            PetView(model: pet, today: today, app: model, client: client, open: open)
                .tabItem { Label("Pet", systemImage: AppTab.pet.symbol) }.tag(AppTab.pet)
            ChatView(model: chats.current,
                     avatar: chats.currentRecord.map { $0.isDefault } ?? true ? PetAvatar.face(of: pet.atlas) : nil,
                     petName: chats.currentRecord.flatMap { $0.isDefault ? nil : $0.displayName } ?? pet.pet?.name ?? "", agents: chats)
                .id(chats.current.agentId ?? defaultAgentID)
                .tabItem { Label("Chat", systemImage: AppTab.chat.symbol) }.badge(chats.waitingCount).tag(AppTab.chat)
            InboxView(model: inbox, memory: memory, onShowChat: { tab = .chat })
                .tabItem { Label("Inbox", systemImage: AppTab.tasks.symbol) }.tag(AppTab.tasks)
            if tracksAgents {
                AgentsView(model: agents)
                    .tabItem { Label("Agents", systemImage: AppTab.agents.symbol) }.tag(AppTab.agents)
            }
            MoreView(dashboards: dashboards, makeDashboard: makeDashboardModel, alerts: alerts, automations: automations, meetings: meetings, uploads: meetingUploads, recorder: meetingRecorder, memory: memory, screen: screen, settings: phoneSettings, phone: nil, path: $morePath)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }.badge(alerts.alerts.count + automations.automations.filter(\.waitsForApproval).count + dashboards.badge + dashboards.waitingForApproval.count)
                .tag(AppTab.more)
        }
        .themedTabBar()
        .environment(\.openInboxItem, { id in
            inbox.focusItem = id
            tab = .tasks
        })
        .environment(\.exitDemo, { [model] in model.exitDemo() })
        .environment(\.terminalChannelFactory, { DemoTerminalChannel() })
        .networkStatusStrip(network)
        .sheet(item: Binding(get: { network.problem }, set: { network.problem = $0 })) { problem in
            ProblemSheet(problem: problem) { network.problem = nil }
        }
        .environment(\.macBackground, MacBackground(id: pet.backgroundID, image: pet.backgroundImage))
        .environment(voice)
        // The Mac's accent colour, when it has one. `nil` leaves the app's own tint, the system blue.
        .tint(pet.accent)
        .environment(\.macAccent, pet.accent ?? .accentColor)
        .environment(\.petName, pet.pet?.name ?? PetDisplayName.unnamed)
        // The alert count and the waiting approvals are on their tabs before the user opens it.
        .task { phoneSettings.start(); alerts.start(); dashboards.start(); chat.start(); chats.start(); pet.start(); automations.start(); startMeetingUploads(); voice.onTranscript = { [chat] text, mode in if mode == .draft { chat.insertDictation(text) } }; voice.onSend = { [chat] in chat.voiceEvent($0) }; chat.resendVoice = { [voice] in await voice.resend($0) }; chat.transcribeSaved = { [voice] in await voice.transcribeSaved($0, $1) }; voice.hasComposerContent = { [chat] in chat.hasComposerContent }; voice.hasEarlierMessages = { [chat] in chat.hasEarlierMessages }; voice.replyText = { [chat] id in chat.items.first { $0.id == id }?.text }; chat.isVoiceMode = { [voice] in voice.voiceModeOn } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { events.reconnectNow(); meetingUploads.retryNow() }
        }
        // The tab bar loses Agents when the Mac turns tracking off; leave the tab first so the selection never points at nothing.
        .onChange(of: tracksAgents) { _, tracks in if !tracks, tab == .agents { tab = .pet } }
        .onChange(of: tab) { previous, next in model.lastTab = next; if previous == .tasks { Task { await inbox.endVisit() } }; if next == .chat { Task { await pet.reloadPet(applyMood: false); await chats.refresh() } } }
        .onDisappear { [inbox, pet, chat, chats, today, agents, alerts, automations, meetings, meetingUploads, memory, screen, phoneSettings, dashboards, voice] in
            meetingUploads.stop()
            voice.stop()
            inbox.stop(); pet.stop(); chat.stop(); chats.stop(); today.stop(); agents.stop(); alerts.stop(); automations.stop(); meetings.stop(); memory.stop(); screen.stop(); phoneSettings.stop(); dashboards.stop()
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
