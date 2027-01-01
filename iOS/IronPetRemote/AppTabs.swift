import IronPetKit
import SwiftUI

/// The tabs of a paired phone. Pet, Inbox, Memory, Automations, Dashboards, Agents, Alerts and Today read the server through the client of
/// `MacLiveScreens`. They read the phone's database, which the sync with the server keeps current, only when the server does not answer
/// and while edits wait in the queue. Meetings read the database. A chat is a session of the server, or a synced one shown read-only.
struct AppTabs: View {
    let model: AppModel
    let phone: PhoneCore
    @State private var tab: AppTab
    @State private var morePath = NavigationPath()
    @State private var inbox: InboxModel
    @State private var memory: MemoryModel
    @State private var automations: AutomationsModel
    @State private var dashboards: DashboardsModel
    /// The coding sessions of the paired Mac.
    @State private var agents: AgentsModel
    /// The alerts of the paired Mac. Dismissing works offline.
    @State private var alerts: AlertsModel
    /// The brief and the recap of the paired Mac.
    @State private var today: TodayModel
    /// The paired Mac's live screens.
    @State private var live: MacLiveScreens
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, phone: PhoneCore, pairing: PairedDevice) {
        self.model = model
        self.phone = phone
        phone.sync.queue.use(pairing: StandaloneSync.key(pairing))
        let models = PairedTabModels(model: model, phone: phone, pairing: pairing)
        _inbox = State(initialValue: models.inbox)
        _memory = State(initialValue: models.memory)
        _automations = State(initialValue: models.automations)
        _dashboards = State(initialValue: models.dashboards)
        _agents = State(initialValue: models.agents)
        _alerts = State(initialValue: models.alerts)
        _today = State(initialValue: models.today)
        _live = State(initialValue: models.live)
        // A paired phone chats with its Mac until the person picks another place in the Chats list. The Mac's own chat opens through the
        // same path as a chat started from that list, so a message waiting in its outbox goes out when the Mac answers.
        _tab = State(initialValue: AppTab.resolved(model.lastTab, tracksAgents: true))
    }

    /// Opens the Mac's own chat when nothing else is open. It runs once when the tabs appear, not in `init`, which SwiftUI runs again on
    /// every re-evaluation of the root view and would pull the person back from a chat they picked.
    static func openDefaultMacChat(phone: PhoneCore, pairing: PairedDevice) {
        guard phone.sync.macChats.open == nil, phone.agent.syncedSession == nil else { return }
        phone.sync.macChats.show(MacChatTarget(pairing: pairing, agentID: nil))
    }

    /// The client of the models that read the phone's data. It is never used, and nothing listens at its address.
    private static var inertClient: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "") }

    /// The name of the pet for texts: the Mac's pet, else the synced record, else the last name the phone saw.
    private var petName: String { Self.petName(live: live, phone: phone) }

    fileprivate static func petName(live: MacLiveScreens, phone: PhoneCore?) -> String {
        PetDisplayName.resolve(mac: live.pet.pet?.name, synced: phone?.agent.recordedPetName, lastKnown: PetSnapshotStore.load()?.name, paired: true)
    }

    /// Whether the Mac tracks coding agents. Off removes the Agents tab. Reads as on until the Mac has answered.
    private var tracksAgents: Bool { live.settings.config?.agents.trackAgents ?? true }

    var body: some View {
        TabView(selection: $tab) {
            petTab
                .tabItem { Label("Pet", systemImage: AppTab.pet.symbol) }.tag(AppTab.pet)
            chatTab
                .tabItem { Label("Chat", systemImage: AppTab.chat.symbol) }.tag(AppTab.chat)
            InboxView(model: inbox, memory: memory, onShowChat: { tab = .chat })
                .tabItem { Label("Inbox", systemImage: AppTab.tasks.symbol) }.tag(AppTab.tasks)
            if tracksAgents {
                agentsTab
                    .tabItem { Label("Agents", systemImage: AppTab.agents.symbol) }.tag(AppTab.agents)
            }
            AppMoreView(model: model, phone: phone, alerts: alerts, memory: memory, automations: automations, dashboards: dashboards, makeDashboard: makeDashboardModel,
                        live: live, path: $morePath)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }
                .badge(alerts.alerts.count + automations.automations.filter(\.waitsForApproval).count + dashboards.badge + dashboards.waitingForApproval.count)
                .tag(AppTab.more)
        }
        .themedTabBar()
        .accessibilityIdentifier("local-tabs")
        // The syncs with the paired Macs drive it: it shows when none of them answers, with the time of the last sync.
        .networkStatusStrip(phone.sync.health)
        .environment(\.macBackground, MacBackground(id: live.pet.backgroundID, image: live.pet.backgroundImage))
        .environment(live.voice)
        // The Mac's accent colour, when it has one. `nil` leaves the app's own tint, the system blue.
        .tint(live.pet.accent)
        .environment(\.macAccent, live.pet.accent ?? .accentColor)
        .environment(\.petName, petName)
        .environment(\.openInboxItem, { id in
            inbox.focusItem = id
            tab = .tasks
        })
        .onChange(of: tab) { previous, next in
            model.lastTab = next
            if previous == .tasks { Task { await inbox.endVisit() } }
        }
        // A sync run may have brought new rows, so the tabs that read the phone's database read it again.
        .onChange(of: phone.sync.revision) { _, _ in
            Task { await inbox.reload(); await memory.reload(); await automations.reload(); await dashboards.reload(); await agents.reload(); await alerts.reload(); await today.reload(); await live.pet.reload() }
        }
        // The tab bar loses Agents when the Mac turns tracking off; leave the tab first so the selection never points at nothing.
        .onChange(of: tracksAgents) { _, tracks in if !tracks, tab == .agents { tab = .pet } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { live.becameActive() }
        }
        .task {
            Self.openDefaultMacChat(phone: phone, pairing: live.pairing)
            inbox.start(); memory.start(); dashboards.start(); automations.start(); agents.start(); alerts.start(); today.start()
            // Set here and not in `init`, which SwiftUI runs for instances it drops: only the one that starts may own the recorder's hooks.
            phone.agent.meetingsModel.attach(live.uploads)
            live.start()
            Self.prepareMacChat(phone: phone, live: live)
            sendWaitingSessionMessages()
            for await _ in phone.sync.health.reconnects() { sendWaitingSessionMessages() }
        }
        .onDisappear { inbox.stop(); memory.stop(); dashboards.stop(); automations.stop(); agents.stop(); alerts.stop(); today.stop(); live.stop() }
        .sheet(item: Binding(get: { phone.sync.health.problem }, set: { phone.sync.health.problem = $0 })) { problem in
            ProblemSheet(problem: problem) { phone.sync.health.problem = nil }
        }
    }

    /// The Pet tab: the pet the paired Mac synced (#942).
    private var petTab: some View {
        PetView(model: live.pet, today: today, app: model, client: live.client, open: open)
    }

    /// The Agents tab reads the sessions the paired Mac synced.
    private var agentsTab: some View { AgentsView(model: agents) }

    /// The chat of the paired Mac: its own chat, or a session of the Chats list.
    private var chatTab: some View {
        StandaloneContent(agent: phone.agent, sync: phone.sync, pairing: live.pairing)
    }

    /// The Mac's own chat, made at launch whatever tab is open. Voice from the Pet tab or the Action button needs a chat to land in before
    /// the Chat tab has appeared, so the voice model is wired to it here. A message typed before this version waited in the outbox file of
    /// this chat, so with one waiting the chat starts now and sends it when the Mac answers, then stops once nothing waits.
    @discardableResult
    static func prepareMacChat(phone: PhoneCore, live: MacLiveScreens) -> ChatModel {
        let target = MacChatTarget(pairing: live.pairing, agentID: nil)
        let label = RemoteDeviceLabel(name: live.pairing.displayName, symbol: SharedSymbols.sourceMac)
        let chat = phone.agent.sessionChats.model(pairing: target.pairing, agentID: nil, device: label)
        chat.wireVoice(live.voice)
        if !FileOutboxStore.forToken(live.pairing.token, pruning: false).load().isEmpty {
            chat.start()
            // On screen, the chat releases itself when it goes. Otherwise it keeps sending until nothing waits, then stops.
            if phone.sync.macChats.open?.key != target.key { phone.agent.sessionChats.release(session: target.key) }
        }
        return chat
    }

    /// Messages typed into a Mac's session or agent chat while the Mac was away wait in files. They go out at launch and when a Mac
    /// answers again, whether or not the person opens that chat.
    private func sendWaitingSessionMessages() {
        let agent = phone.agent
        agent.sessionChats.sendWaiting(pairings: phone.sync.pairings, agentID: { agent.chats.agentID(of: $0) },
                                       device: { RemoteDeviceLabel(name: $0.displayName, symbol: SharedSymbols.sourceMac) })
    }

    /// The model of one dashboard that is opened. A tap that sent the pet a prompt switches to the Chat tab.
    private func makeDashboardModel(_ id: String) -> DashboardViewModel {
        let local = CachedDashboards(database: phone.agent.database)
        // The Mac that runs the dashboard answers it, whichever Mac the phone chats with. Without a pairing to it, or while it does
        // not answer, the saved view shows read-only.
        let saved = (try? local.view(id))?.dashboard
        let route = DashboardHostRoute.resolve(host: saved?.host, hostName: saved?.hostName, pairings: phone.sync.pairings)
        let viewModel: DashboardViewModel
        if let client = route.client {
            viewModel = DashboardViewModel(id: id, client: client, events: SharedEventSource(EventConnection(client: client)),
                                           network: phone.sync.health, onUnauthorized: {})
        } else {
            viewModel = DashboardViewModel(id: id, client: Self.inertClient, events: NoEvents(), onUnauthorized: {})
            viewModel.localOnly = true
        }
        viewModel.local = local
        viewModel.hostName = route.hostName
        viewModel.openChat = { tab = .chat }
        viewModel.openLink = { UIApplication.shared.open($0) }
        return viewModel
    }

    /// A Today item opens the tab that holds its target. A session opens its detail.
    private func open(_ target: TodayTarget) {
        guard let next = AppTab.tab(for: target), next != .agents || tracksAgents else { return }
        if target.type == .session { agents.pendingDetail = target.id }
        if let destination = MoreDestination.destination(for: target), let mapped = AppMoreDestination(destination) { morePath = NavigationPath([mapped]) }
        tab = next
    }
}

/// The models of a paired phone's tabs, all built on the one client and the one event socket of `MacLiveScreens`. `AppTabs` holds them in
/// `State`; the tests build them the same way.
@MainActor
struct PairedTabModels {
    let inbox: InboxModel
    let memory: MemoryModel
    let automations: AutomationsModel
    let dashboards: DashboardsModel
    let agents: AgentsModel
    let alerts: AlertsModel
    let today: TodayModel
    let live: MacLiveScreens

    init(model: AppModel, phone: PhoneCore, pairing: PairedDevice) {
        // A pairing made before node ids were exchanged learns its Mac's node at the first sync, so the node is read at each load.
        let macNode: () -> String? = { [weak sync = phone.sync] in
            sync?.pairings.first { $0.deviceID == pairing.deviceID }?.nodeID ?? pairing.nodeID
        }
        // Every tab reads the server through the client of `live`, and they share its one event socket. The phone's database is the cache:
        // a tab reads it when the server does not answer, and while edits wait in the queue.
        let live = MacLiveScreens(pairing: pairing, model: model, network: phone.sync.health, sync: phone.sync, database: phone.agent.database,
                                  recordings: phone.agent.recordings, node: macNode)
        let (client, events, network) = (live.client, live.events, live.network)
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        let waiting: () -> Bool = { [weak queue = phone.sync.queue] in (queue?.count ?? 0) > 0 }
        let resolveName: () -> String = { [weak phone] in AppTabs.petName(live: live, phone: phone) }
        let inbox = InboxModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        inbox.local = LocalInboxSource(database: phone.agent.database, edits: phone.sync.edits)
        inbox.hasWaitingEdits = waiting
        self.inbox = inbox
        let memory = MemoryModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        memory.local = LocalMemorySource(memory: phone.agent.memory, edits: phone.sync.edits)
        memory.hasWaitingEdits = waiting
        self.memory = memory
        let automations = AutomationsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        automations.local = CachedAutomations(database: phone.agent.database)
        automations.petName = resolveName
        self.automations = automations
        let dashboards = DashboardsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        dashboards.local = CachedDashboards(database: phone.agent.database)
        let pairings = { [weak sync = phone.sync] in sync?.pairings ?? [] }
        dashboards.hostClient = { DashboardHostRoute.resolve(host: $0.host, hostName: $0.hostName, pairings: pairings()).client }
        self.dashboards = dashboards
        let agents = AgentsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        agents.local = CachedCodingSessions(database: phone.agent.database, node: macNode)
        agents.petName = resolveName
        self.agents = agents
        let alerts = AlertsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        alerts.local = PhoneAlerts(database: phone.agent.database, queue: phone.sync.queue, node: macNode)
        alerts.hasWaitingEdits = waiting
        alerts.petName = resolveName
        self.alerts = alerts
        let today = TodayModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        today.local = CachedToday(database: phone.agent.database, node: macNode)
        today.hasWaitingEdits = waiting
        self.today = today
        self.live = live
    }
}

/// A screen of the More tab. `memoryPage` and `dashboard` are pushed from inside another screen, as on the phone's other tabs.
enum AppMoreDestination: Hashable {
    case alerts, automations, meetings, memory, screen, settings

    /// The destination a Today item names, when More has a screen for it.
    init?(_ destination: MoreDestination) {
        switch destination {
        case .alerts: self = .alerts
        case .automations: self = .automations
        case .meetings: self = .meetings
        case .memory: self = .memory
        case .screen: self = .screen
        case .settings: self = .settings
        default: return nil
        }
    }
}

/// The More tab: dashboards, then the screens of the tabs. Alerts, Automations, Meetings, Memory and Dashboards run on the phone's data,
/// and Screen reads the paired Mac live.
struct AppMoreView: View {
    let model: AppModel
    let phone: PhoneCore
    let alerts: AlertsModel
    let memory: MemoryModel
    let automations: AutomationsModel
    let dashboards: DashboardsModel
    let makeDashboard: (String) -> DashboardViewModel
    let live: MacLiveScreens
    @Binding var path: NavigationPath

    var body: some View {
        NavigationStack(path: $path) {
            List {
                DashboardsSection(model: dashboards)
                Group {
                    NavigationLink(value: AppMoreDestination.alerts) {
                        HStack {
                            Label("Alerts", systemImage: SharedSymbols.alerts)
                            Spacer()
                            if !alerts.alerts.isEmpty { Text("\(alerts.alerts.count)").foregroundStyle(.secondary) }
                        }
                    }.accessibilityIdentifier("more-alerts")
                    NavigationLink(value: AppMoreDestination.automations) {
                        HStack {
                            Label("Automations", systemImage: SharedSymbols.automations)
                            Spacer()
                            let waiting = automations.automations.filter(\.waitsForApproval).count
                            if waiting > 0 { Text("\(waiting) waiting").foregroundStyle(.orange) }
                        }
                    }.accessibilityIdentifier("more-automations")
                    row("Meetings", SharedSymbols.meetings, "more-meetings", .meetings)
                    row("Memory", SharedSymbols.memory, "more-memory", .memory)
                    row("Screen", SharedSymbols.screen, "more-screen", .screen)
                    row("Settings", SharedSymbols.settings, "more-settings", .settings)
                }.listRowBackground(SharedTheme.card)
            }
            .navigationTitle("More")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
            // A link inside a memory page pushes the next page, and a dashboard opens from the list at the top.
            .navigationDestination(for: MoreDestination.self) { destination in
                switch destination {
                case .memoryPage(let id): MemoryPageView(model: memory, id: id)
                case .dashboard(let id): DashboardDetailView(list: dashboards, id: id, makeModel: makeDashboard)
                default: EmptyView()
                }
            }
            .navigationDestination(for: AppMoreDestination.self) { destination in
                switch destination {
                case .alerts: AlertsView(model: alerts)
                case .automations: LocalAutomationsScreen(model: automations)
                case .meetings: StandaloneMeetingsView(agent: phone.agent, sync: phone.sync)
                case .memory: MemoryView(model: memory)
                case .screen: ScreenView(model: live.screen)
                case .settings: PhoneSettingsView(model: live.settings, phone: (model, phone))
                }
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ id: String, _ destination: AppMoreDestination) -> some View {
        NavigationLink(value: destination) { Label(title, systemImage: symbol) }.accessibilityIdentifier(id)
    }
}

/// The synced automations, read from the phone's database each time the screen opens.
struct LocalAutomationsScreen: View {
    let model: AutomationsModel

    var body: some View {
        LocalAutomationsView(items: model.localItems, model: model).task { await model.reload() }
    }
}
