import IronPetKit
import SwiftUI

/// The tabs of the app, paired or not. Pet, Chat, Inbox, Memory, Automations, Dashboards and Meetings read the phone's own database, which
/// the syncs with the paired Macs keep current, so they open with the Mac away. A chat is a session on the phone or on a Mac. A phone with a
/// Mac paired also has that Mac's own screens (`MacLiveScreens`: Screen text and the Mac's settings), which it reads while the Mac answers.
/// Without a Mac, those screens say how to pair a computer.
struct AppTabs: View {
    let model: AppModel
    let phone: PhoneCore
    @State private var tab: AppTab
    @State private var morePath = NavigationPath()
    @State private var inbox: InboxModel
    @State private var memory: MemoryModel
    @State private var automations: AutomationsModel
    @State private var dashboards: DashboardsModel
    /// The coding sessions of the paired Mac, from the phone's database. Mark as seen and Ask Ghost still go to the Mac.
    @State private var agents: AgentsModel
    /// The alerts of the paired Mac, from the phone's database. Dismissing works offline, and Ask Ghost still goes to the Mac.
    @State private var alerts: AlertsModel
    /// The brief and the recap of the paired Mac, from the phone's database.
    @State private var today: TodayModel
    /// The paired Mac's live screens. Nil with no Mac paired.
    @State private var live: MacLiveScreens?
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, phone: PhoneCore, pairing: PairedDevice?) {
        self.model = model
        self.phone = phone
        // Nothing here talks to a computer: the models have no client of their own to use and read the phone's data.
        let client = Self.inertClient
        let inbox = InboxModel(client: client, events: NoEvents(), onUnauthorized: {})
        inbox.local = LocalInboxSource(inbox: phone.agent.inbox, database: phone.agent.database)
        inbox.localOnly = true
        _inbox = State(initialValue: inbox)
        let memory = MemoryModel(client: client, events: NoEvents(), onUnauthorized: {})
        memory.local = LocalMemorySource(memory: phone.agent.memory)
        memory.localOnly = true
        _memory = State(initialValue: memory)
        let automations = AutomationsModel(client: client, events: NoEvents(), onUnauthorized: {})
        automations.local = LocalAutomations(database: phone.agent.database)
        automations.localOnly = true
        _automations = State(initialValue: automations)
        let dashboards = DashboardsModel(client: client, events: NoEvents(), onUnauthorized: {})
        dashboards.local = LocalDashboards(database: phone.agent.database)
        dashboards.localOnly = true
        let pairings = { [weak sync = phone.sync] in sync?.pairings ?? [] }
        dashboards.hostClient = { DashboardHostRoute.resolve(host: $0.host, hostName: $0.hostName, pairings: pairings(), current: pairing?.deviceID).client }
        _dashboards = State(initialValue: dashboards)
        let agents = AgentsModel(client: client, events: NoEvents(), network: phone.sync.health, onUnauthorized: {})
        // A pairing made before node ids were exchanged learns its Mac's node at the first sync, so the node is read at each load.
        let macNode: () -> String? = { [weak sync = phone.sync] in
            guard let pairing else { return nil }
            return sync?.pairings.first { $0.deviceID == pairing.deviceID }?.nodeID ?? pairing.nodeID
        }
        agents.local = LocalCodingSessions(database: phone.agent.database, node: macNode)
        agents.localOnly = true
        _agents = State(initialValue: agents)
        let alerts = AlertsModel(client: client, events: NoEvents(), network: phone.sync.health, onUnauthorized: {})
        alerts.local = LocalAlerts(database: phone.agent.database, node: macNode)
        alerts.localOnly = true
        _alerts = State(initialValue: alerts)
        let today = TodayModel(client: client, events: NoEvents(), network: phone.sync.health, onUnauthorized: {})
        today.local = LocalToday(database: phone.agent.database, node: macNode)
        today.localOnly = true
        _today = State(initialValue: today)
        let live = pairing.map { MacLiveScreens(pairing: $0, model: model, network: phone.sync.health, sync: phone.sync, database: phone.agent.database, node: macNode) }
        let resolveName: () -> String = { [weak phone] in Self.petName(live: live, phone: phone) }
        agents.petName = resolveName
        alerts.petName = resolveName
        automations.petName = resolveName
        agents.actions = live?.client
        alerts.actions = live?.client
        _live = State(initialValue: live)
        // A paired phone chats with its Mac until the person picks another place in the Chats list. The Mac's own chat opens through the
        // same path as a chat started from that list, so a message waiting in its outbox goes out when the Mac answers.
        _tab = State(initialValue: AppTab.resolved(model.lastTab, tracksAgents: true))
    }

    /// Opens the Mac's own chat when nothing else is open. It runs once when the tabs appear, not in `init`, which SwiftUI runs again on
    /// every re-evaluation of the root view and would pull the person back from a chat they picked.
    static func openDefaultMacChat(phone: PhoneCore, pairing: PairedDevice?) {
        guard let pairing, phone.sync.macChats.open == nil, phone.agent.syncedSession == nil else { return }
        phone.sync.macChats.show(MacChatTarget(pairing: pairing, agentID: nil))
    }

    /// The client of the models that read the phone's data. It is never used, and nothing listens at its address.
    private static var inertClient: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "") }

    /// The name of the pet for texts: the Mac's pet, else the synced record, else the last name the phone saw.
    private var petName: String { Self.petName(live: live, phone: phone) }

    private static func petName(live: MacLiveScreens?, phone: PhoneCore?) -> String {
        PetDisplayName.resolve(mac: live?.pet.pet?.name, synced: phone?.agent.recordedPetName, lastKnown: PetSnapshotStore.load()?.name, paired: live != nil)
    }

    /// Whether the Mac tracks coding agents. Off removes the Agents tab. Reads as on until the Mac has answered.
    private var tracksAgents: Bool { live?.settings.config?.agents.trackAgents ?? true }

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
                        live: live, path: $morePath, pairComputer: openSettings)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }
                .badge((live == nil ? 0 : alerts.alerts.count) + automations.automations.filter(\.waitsForApproval).count + dashboards.badge + dashboards.waitingForApproval.count)
                .tag(AppTab.more)
        }
        .themedTabBar()
        .accessibilityIdentifier("local-tabs")
        // The syncs with the paired Macs drive it: it shows when none of them answers, with the time of the last sync.
        .networkStatusStrip(phone.sync.health)
        .environment(\.macBackground, live.map { MacBackground(id: $0.pet.backgroundID, image: $0.pet.backgroundImage) } ?? MacBackground())
        .environment(live?.voice ?? phone.voice)
        // The Mac's accent colour, when it has one. `nil` leaves the app's own tint, the system blue.
        .tint(live?.pet.accent)
        .environment(\.macAccent, live?.pet.accent ?? .accentColor)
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
            Task { await inbox.reload(); await memory.reload(); await automations.reload(); await dashboards.reload(); await agents.reload(); await alerts.reload(); await today.reload(); await live?.pet.reload() }
        }
        // The tab bar loses Agents when the Mac turns tracking off; leave the tab first so the selection never points at nothing.
        .onChange(of: tracksAgents) { _, tracks in if !tracks, tab == .agents { tab = .pet } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { live?.becameActive() }
        }
        .task {
            Self.openDefaultMacChat(phone: phone, pairing: live?.pairing)
            inbox.start(); memory.start(); dashboards.start(); automations.start(); agents.start(); alerts.start(); today.start()
            live?.start()
            deliverQueuedItems()
            if let live { Self.prepareMacChat(phone: phone, live: live) }
            sendWaitingSessionMessages()
        }
        .onDisappear { inbox.stop(); memory.stop(); dashboards.stop(); automations.stop(); agents.stop(); alerts.stop(); today.stop(); live?.stop() }
        .sheet(item: Binding(get: { phone.sync.health.problem }, set: { phone.sync.health.problem = $0 })) { problem in
            ProblemSheet(problem: problem) { phone.sync.health.problem = nil }
        }
        .pairingSummarySheet(phone.sync)
    }

    /// The Pet tab: the pet the paired Mac synced (#942), else the screen that pairs one.
    @ViewBuilder private var petTab: some View {
        if let live {
            PetView(model: live.pet, today: today, app: model, client: live.client, open: open)
        } else {
            PairComputerView(app: model)
        }
    }

    /// The Agents tab reads the sessions the paired Mac synced. Without a Mac it says how to pair one.
    @ViewBuilder private var agentsTab: some View {
        if live != nil {
            AgentsView(model: agents)
        } else {
            NeedsComputerView(title: "Agents", detail: "Coding agents that \(petName) watches on a computer show up here. Pair one in Settings.", open: openSettings, symbol: SharedSymbols.agents)
        }
    }

    /// The chat of the phone, or of a Mac. With a Mac paired the tab always has a chat. With none, it needs the phone agent.
    @ViewBuilder private var chatTab: some View {
        if live != nil || phone.agent.phoneAgentEnabled {
            StandaloneContent(agent: phone.agent, voice: phone.voice, sync: phone.sync, openSettings: openSettings)
        } else {
            NeedsComputerView(title: "Chat", detail: "Turn on the phone agent in Settings to chat on this phone, or pair a computer to chat with its agents.",
                              open: openSettings, symbol: SharedSymbols.chat)
        }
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

    /// Items the old Phone agent screen queued for the Mac go out when the Mac answers, and again whenever the connection comes back.
    private func deliverQueuedItems() {
        guard let live else { return }
        let reconnects = phone.sync.health.reconnects()
        let remote = ClientInboxRemote(live.client)
        Task {
            await PhoneInbox(store: FileInboxQueueStore(), remote: remote).flush()
            for await _ in reconnects {
                await PhoneInbox(store: FileInboxQueueStore(), remote: remote).flush()
                sendWaitingSessionMessages()
            }
        }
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
        let local = LocalDashboards(database: phone.agent.database)
        // The Mac that runs the dashboard answers it, whichever Mac the phone chats with. Without a pairing to it, or while it does
        // not answer, the saved view shows read-only.
        let saved = (try? local.view(id))?.dashboard
        let route = DashboardHostRoute.resolve(host: saved?.host, hostName: saved?.hostName, pairings: phone.sync.pairings, current: live?.pairing.deviceID)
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

    private func openSettings() {
        morePath = NavigationPath([AppMoreDestination.settings])
        tab = .more
    }
}

/// A screen of the More tab. `memoryPage` and `dashboard` are pushed from inside another screen, as on the phone's other tabs.
enum AppMoreDestination: Hashable {
    case needsComputer(String), alerts, automations, meetings, memory, screen, settings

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

/// The Pet tab of a phone with no computer: the pet lives on a computer, so this is where one is paired. Settings pairs more of them
/// at any time.
struct PairComputerView: View {
    let app: AppModel
    @State private var pairing: PairingModel
    @State private var scanning = false

    init(app: AppModel) {
        self.app = app
        // The node id of the phone's own data, so the computer lists this phone as a sync peer. Read without opening the database for writing.
        _pairing = State(initialValue: PairingModel(deviceName: PhoneDeviceName().current,
                                                    nodeID: { StandaloneDatabase.existingNodeID(in: StandaloneAgentModel.defaultDirectory) },
                                                    onPaired: { [weak app] device in app?.completePairing(device) }))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 12) {
                        Image(systemName: SharedSymbols.pet)
                            .font(.system(size: 56, weight: .medium))
                            .frame(width: 96, height: 96)
                            .chromeGlass(in: Circle())
                            .accessibilityHidden(true)
                        Text("Your Mac's pet, on your phone").font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        Text("Pair a computer to see its pet, agents and alerts here. Chat, Inbox and Memory already work on this phone.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 12)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("pairing-hero")
                    if let notice = app.notice {
                        Text(notice).font(.subheadline).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                            .chromeGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .accessibilityIdentifier("pairing-notice")
                    }
                    PairingControls(pairing: pairing, scanning: $scanning)
                }
                .padding()
            }
            .navigationTitle("IronPet")
            .navigationBarTitleDisplayMode(.inline)
            // The tabs of the computer replace these once the Mac says Allow. Until then only the pairing screen is on show.
            .toolbar(pairing.isBusy ? .hidden : .automatic, for: .tabBar)
            .themedScreen()
            .sheet(isPresented: $scanning) {
                ScannerSheet { code in
                    scanning = false
                    pairing.linkText = code
                    pairing.submit(code)
                }
            }
        }
    }
}

/// A screen only a computer can fill, with the way to pair one.
struct NeedsComputerView: View {
    let title: String
    let detail: String
    let open: () -> Void
    var symbol = SharedSymbols.pet
    /// False when the screen is pushed inside a stack that already exists, as under More.
    var ownsStack = true

    var body: some View {
        if ownsStack {
            NavigationStack { content }.accessibilityIdentifier("needs-computer")
        } else {
            // A container, so the button keeps its own identifier under this one.
            content.accessibilityElement(children: .contain).accessibilityIdentifier("needs-computer")
        }
    }

    private var content: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(detail)
        } actions: {
            Button("Pair a computer", action: open).buttonStyle(.borderedProminent).accessibilityIdentifier("pair-computer-button")
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
    }
}

/// The More tab: dashboards, then the screens of the tabs. Alerts read the phone's database and Screen reads the paired Mac live (Screen undecided), and both say
/// how to pair a Mac without one. Automations, Meetings, Memory and Dashboards run on the phone's data.
struct AppMoreView: View {
    let model: AppModel
    let phone: PhoneCore
    let alerts: AlertsModel
    let memory: MemoryModel
    let automations: AutomationsModel
    let dashboards: DashboardsModel
    let makeDashboard: (String) -> DashboardViewModel
    let live: MacLiveScreens?
    @Binding var path: NavigationPath
    let pairComputer: () -> Void

    var body: some View {
        NavigationStack(path: $path) {
            List {
                DashboardsSection(model: dashboards)
                Group {
                    if let live {
                        NavigationLink(value: AppMoreDestination.alerts) {
                            HStack {
                                Label("Alerts", systemImage: SharedSymbols.alerts)
                                Spacer()
                                if !alerts.alerts.isEmpty { Text("\(alerts.alerts.count)").foregroundStyle(.secondary) }
                            }
                        }.accessibilityIdentifier("more-alerts")
                    } else {
                        row("Alerts", SharedSymbols.alerts, "more-alerts", .needsComputer("Alerts"))
                    }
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
                    row("Screen", SharedSymbols.screen, "more-screen", live == nil ? .needsComputer("Screen") : .screen)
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
                case .needsComputer(let title):
                    NeedsComputerView(title: title, detail: "\(title) come from a computer. Pair one in Settings.", open: pairComputer, ownsStack: false)
                case .alerts: AlertsView(model: alerts)
                case .automations: LocalAutomationsScreen(model: automations)
                case .meetings: StandaloneMeetingsView(agent: phone.agent, sync: phone.sync)
                case .memory: MemoryView(model: memory)
                case .screen: if let live { ScreenView(model: live.screen) }
                case .settings:
                    if let live { PhoneSettingsView(model: live.settings, phone: (model, phone)) } else { PhoneOwnSettingsView(app: model, agent: phone.agent, sync: phone.sync) }
                }
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ id: String, _ destination: AppMoreDestination) -> some View {
        NavigationLink(value: destination) { Label(title, systemImage: symbol) }.accessibilityIdentifier(id)
    }
}

/// The synced automations of a phone with no computer, read from the phone's database each time the screen opens.
struct LocalAutomationsScreen: View {
    let model: AutomationsModel

    var body: some View {
        LocalAutomationsView(items: model.localItems, model: model).task { await model.reload() }
    }
}
