import IronPetKit
import SwiftUI

/// The tabs of a phone with no computer paired. They look as a paired phone's do. Chat is the agent on this phone, and Inbox and Memory
/// read the phone's own data in the same screens. The screens that only a computer can fill say so and point to Settings, where a
/// computer is paired at any time.
struct LocalTabs: View {
    let model: AppModel
    let phone: PhoneCore
    @State private var tab: AppTab
    @State private var morePath: [LocalMoreDestination] = []
    @State private var inbox: InboxModel
    @State private var memory: MemoryModel
    @State private var automations: AutomationsModel

    init(model: AppModel, phone: PhoneCore) {
        self.model = model
        self.phone = phone
        _tab = State(initialValue: model.lastTab)
        // Nothing here talks to a computer: the models have no client of their own to use and read the phone's data.
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "")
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
    }

    var body: some View {
        TabView(selection: $tab) {
            PairComputerView(app: model)
                .tabItem { Label("Pet", systemImage: AppTab.pet.symbol) }.tag(AppTab.pet)
            chatTab
                .tabItem { Label("Chat", systemImage: AppTab.chat.symbol) }.tag(AppTab.chat)
            InboxView(model: inbox, memory: memory)
                .tabItem { Label("Inbox", systemImage: AppTab.tasks.symbol) }.tag(AppTab.tasks)
            NeedsComputerView(title: "Agents", detail: "Coding agents that Ghost watches on a computer show up here. Pair one in Settings.", open: openSettings, symbol: SharedSymbols.agents)
                .tabItem { Label("Agents", systemImage: AppTab.agents.symbol) }.tag(AppTab.agents)
            LocalMoreView(model: model, phone: phone, memory: memory, automations: automations, path: $morePath, pairComputer: openSettings)
                .tabItem { Label("More", systemImage: AppTab.more.symbol) }.tag(AppTab.more)
        }
        .themedTabBar()
        // The syncs with the paired Macs drive it: it shows when none of them answers, with the time of the last sync.
        .networkStatusStrip(phone.sync.health)
        .onChange(of: tab) { _, next in model.lastTab = next }
        .task { inbox.start(); memory.start() }
        .onDisappear { inbox.stop(); memory.stop() }
        .pairingSummarySheet(phone.sync)
        .accessibilityIdentifier("local-tabs")
    }

    /// The phone's chat while the phone agent is on. Off, and with no computer, nothing can answer, so the tab says how to fix that.
    @ViewBuilder private var chatTab: some View {
        if phone.agent.phoneAgentEnabled {
            StandaloneContent(agent: phone.agent, voice: phone.voice, sync: phone.sync, openSettings: openSettings)
        } else {
            NeedsComputerView(title: "Chat", detail: "Turn on the phone agent in Settings to chat on this phone, or pair a computer to chat with its agents.",
                              open: openSettings, symbol: SharedSymbols.chat)
        }
    }

    private func openSettings() {
        morePath = [.settings]
        tab = .more
    }
}

enum LocalMoreDestination: Hashable {
    case needsComputer(String), automations, meetings, memory, settings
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

/// The More tab of a phone with no computer: the rows of the paired phone's More, each opening its screen. A screen that needs a
/// computer says so. Memory, Meetings and Settings run on the phone.
struct LocalMoreView: View {
    let model: AppModel
    let phone: PhoneCore
    let memory: MemoryModel
    let automations: AutomationsModel
    @Binding var path: [LocalMoreDestination]
    let pairComputer: () -> Void

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Group {
                    row("Alerts", SharedSymbols.alerts, "more-alerts", .needsComputer("Alerts"))
                    row("Automations", SharedSymbols.automations, "more-automations", .automations)
                    row("Meetings", SharedSymbols.meetings, "more-meetings", .meetings)
                    row("Memory", SharedSymbols.memory, "more-memory", .memory)
                    row("Screen", SharedSymbols.screen, "more-screen", .needsComputer("Screen"))
                    row("Settings", SharedSymbols.settings, "more-settings", .settings)
                }.listRowBackground(SharedTheme.card)
            }
            .navigationTitle("More")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
            // A link inside a memory page pushes the next page, as it does on a paired phone.
            .navigationDestination(for: MoreDestination.self) { destination in
                if case .memoryPage(let id) = destination { MemoryPageView(model: memory, id: id) }
            }
            .navigationDestination(for: LocalMoreDestination.self) { destination in
                switch destination {
                case .needsComputer(let title):
                    NeedsComputerView(title: title, detail: "\(title) come from a computer. Pair one in Settings.", open: pairComputer, ownsStack: false)
                case .automations: LocalAutomationsScreen(model: automations)
                case .meetings: StandaloneMeetingsView(agent: phone.agent, sync: phone.sync)
                case .memory: MemoryView(model: memory)
                case .settings: PhoneOwnSettingsView(app: model, agent: phone.agent, sync: phone.sync)
                }
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ id: String, _ destination: LocalMoreDestination) -> some View {
        NavigationLink(value: destination) { Label(title, systemImage: symbol) }.accessibilityIdentifier(id)
    }
}

/// The synced automations of a phone with no computer, read from the phone's database each time the screen opens.
struct LocalAutomationsScreen: View {
    let model: AutomationsModel

    var body: some View {
        LocalAutomationsView(items: model.localItems).task { await model.reload() }
    }
}
