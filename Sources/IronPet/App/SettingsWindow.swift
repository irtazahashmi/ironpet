import AppKit
import IronPetKit
import IronPetCore
import SwiftUI
import UniformTypeIdentifiers
import IronPetMacServer

/// What the settings window needs from the rest of the app, beyond `ConfigStore`.
@MainActor
final class SettingsModel: ObservableObject {
    struct Actions {
        /// Global hotkeys are paused while a shortcut is being recorded, so pressing the current one records it.
        var suspendHotKeys: (Bool) -> Void
        /// Opens the chat and sends the "build a new pet" prompt in the current thread.
        var buildPet: (String) -> Void
    }

    let actions: Actions
    /// The adapters the settings pages use: the voice key's secret store and the process spawner that probes for agents.
    /// `AppDelegate` sets the Mac one before the window can open.
    var platform: Platform = .unsupported
    /// The saved API keys. `AppDelegate` sets the real list; the default finds no key.
    var apiKeys = APIKeys.unsupported
    /// The one Keychain unlock state. `AppDelegate` attaches the store.
    let keychainAccess = KeychainAccessModel()
    var voiceKey: VoiceKey { VoiceKey(store: platform.secrets, keys: apiKeys) }
    /// The Composio sign-in, for Settings → Connections. Nil in preview renders.
    var composio: ComposioAPI?
    /// The direct and custom connections, and the Connect flow. Nil in preview renders.
    var connections: ConnectionsAPI?
    var connectFlow: ConnectFlow?
    /// Connecting the Mac's Calendar and Reminders for agents. Nil in preview renders that do not show it.
    var deviceApps: DeviceAppsAPI?
    /// Set once the app has built it, before the window can open.
    var automations: AutomationsAPI?
    /// The pets, for Settings → General → Pets. Nil without a database.
    var agentRecords: AgentRecordsAPI?
    /// The meeting controller, for labelling the voices of the last meeting.
    var meeting: MeetingsAPI?
    /// The chat's reply reader, so Preview and a reply never talk over each other. Nil in preview renders.
    var voice: VoiceAPI?
    /// Screen capture, built with the database. Nil only before the app has started.
    var capture: ScreenAPI?
    /// The daily journal, for its switch and its delete button on the Screen tab.
    var journal: JournalAPI?
    /// The desktop agent's rules, for Settings → Desktop agent → Triggers. Nil in preview renders.
    var desktop: DesktopAPI?
    /// The desktop actions agents took, newest first.
    var desktopLog: () -> [ActivityEvent] = { [] }
    /// Ghost's memory, built with the database. Nil only before the app has started.
    var memory: MemorySettingsModel?
    /// The prompts ironpet sends on its own. Nil in preview renders until one sets it.
    var prompts: PromptsAPI?
    /// The writing rules reply drafts follow. Nil in preview renders until one sets it.
    var writingStyle: WritingStyleAPI?
    /// Opens the main window on its Screen section.
    var showScreenSection: () -> Void = {}
    /// Opens the main window on its Memory section.
    var showMemorySection: () -> Void = {}
    /// The self-updater. Nil in preview renders.
    var updates: UpdateController?
    /// Opens the execution log window, for one automation or all of them.
    var showLogs: (String?) -> Void = { _ in }
    /// Opens the desktop helper's log window.
    var showHelperLog: () -> Void = {}
    /// Settings → Inbox → "Review all now": starts an inbox review of every open item.
    var reviewInboxNow: () -> Void = {}
    /// Sends what the user wants to the chat, for the agent to create the automation.
    var createWithAgent: (String) -> Void = { _ in }
    /// Shortcut config strings that failed to register (taken by another app or invalid).
    @Published var failedHotKeys: Set<String> = []
    /// The row of the Keyboard shortcuts page to scroll to, set by the "Change in Keyboard shortcuts" links. The page clears it.
    @Published var focusShortcut: String?
    @Published var launchAtLogin = LoginItem.isEnabled
    let pets = PetGalleryModel()
    private let announcer: Announcer
    let telegram: TelegramBridge
    /// The remote API, set once the app has built it.
    var remote: RemoteController?
    /// Settings → Permissions, built with the platform. Nil in preview renders that set none.
    var permissions: PermissionsAPI?
    /// The latest statuses the pages' permission lines read, merged from each page's own refresh.
    @Published var permissionRows: [PermissionRow] = []
    /// The permission row the Permissions page scrolls to, then clears. Set it through `showPermission`.
    @Published var permissionFocus: SystemPermission?
    /// The selected page's tag, kept so the window reopens on it. Tests set it to screenshot a page.
    @Published var tab = UserDefaults.standard.string(forKey: "settingsTab").flatMap { SettingsView.page($0)?.tag } ?? "general" {
        didSet { UserDefaults.standard.set(tab, forKey: "settingsTab") }
    }

    /// Reads these statuses again and keeps them for the pages' status lines.
    func refreshPermissionLines(_ wanted: [SystemPermission]) async {
        guard let api = permissions, !wanted.isEmpty else { return }
        let fresh = await api.refresh(wanted)
        var rows = permissionRows.filter { old in !wanted.contains(old.permission) }
        rows.append(contentsOf: fresh)
        if rows != permissionRows { permissionRows = rows }
    }

    /// Opens the Permissions page on this permission's row.
    func showPermission(_ permission: SystemPermission) {
        tab = "permissions"
        permissionFocus = permission
    }

    init(actions: Actions, announcer: Announcer, telegram: TelegramBridge) {
        self.actions = actions
        self.announcer = announcer
        self.telegram = telegram
    }

    var alsoSystemNotifications: Bool {
        get { announcer.alsoSystemNotifications }
        set {
            objectWillChange.send()
            announcer.alsoSystemNotifications = newValue
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        LoginItem.set(on)
        launchAtLogin = LoginItem.isEnabled
    }

    func refresh() {
        launchAtLogin = LoginItem.isEnabled
        SettingsAPI.live.reloadIfChanged()
    }
}

@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private let model: SettingsModel
    /// Where the window was when it closed. The window and its SwiftUI pages are released on close (they hold tens of
    /// megabytes of view graph and layer memory) and built again on open, at this frame.
    private var closedFrame: NSRect?
    private var closingWindow: NSWindow?

    init(model: SettingsModel) {
        self.model = model
    }

    var windowNumber: Int { window?.windowNumber ?? 0 }

    func close() { window?.close() }

    /// Draws the window's own contents to a PNG, for tests; needs no screen-recording permission.
    func snapshot(to url: URL) -> Bool {
        guard let window else { return false }
        // Composited pixels of this process's own window, so the sidebar material and the traffic lights are included.
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming]) else { return false }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    /// The title stays "Settings" for accessibility and the Window menu but is not drawn; the sidebar runs under the
    /// title bar, and the selected page's name is drawn by `SettingsHeader`.
    static func configure(_ window: NSWindow) {
        window.title = "Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
    }

    func show() {
        model.refresh()
        if window != nil, window === closingWindow { window = nil } // reopened before the release below ran
        if window == nil {
            // A fixed SwiftUI height plus the hosting controller's auto sizing both set the window height,
            // which logs "AttributeGraph: cycle detected" on tab switches. Only the width stays in SwiftUI.
            let host = NSHostingController(rootView: SettingsView(model: model))
            host.sizingOptions = []
            let window = NSWindow(contentViewController: host)
            Self.configure(window)
            OwnWindowRegistry.shared.register(window, name: DesktopOwnWindows.label, role: .covering)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: SettingsView.width, height: 600))
            if let closedFrame { window.setFrame(closedFrame, display: false) } else { window.center() }
            self.window = window
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncGalleryActivity() }
                },
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.windowClosed() }
                },
            ]
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        model.pets.setWindowShown(true)
    }

    private var observers: [NSObjectProtocol] = []

    /// Drops the window, so its pages and their layers are freed. `show()` builds them again.
    private func windowClosed() {
        model.pets.setWindowShown(false)
        guard let closing = window else { return }
        closedFrame = closing.frame
        closingWindow = closing
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        // After AppKit finishes closing it; releasing a window inside its own willClose crashes.
        DispatchQueue.main.async { [weak self] in
            closing.contentViewController = nil
            if self?.window === closing { self?.window = nil }
            if self?.closingWindow === closing { self?.closingWindow = nil }
        }
    }

    /// Pauses the pet previews while the window is minimized or covered.
    private func syncGalleryActivity() {
        guard let window else { return }
        model.pets.setWindowShown(window.isVisible && window.occlusionState.contains(.visible))
    }
}

struct SettingsView: View {
    struct Page {
        let tag: String
        let title: String
        let symbol: String
    }

    static let pages = [
        Page(tag: "general", title: "General", symbol: SharedSymbols.settings),
        Page(tag: "shortcuts", title: "Keyboard shortcuts", symbol: "keyboard"),
        Page(tag: "permissions", title: "Permissions", symbol: "lock.shield"),
        Page(tag: "memory", title: "Memory", symbol: SharedSymbols.memory),
        Page(tag: "inbox", title: "Inbox", symbol: "tray"),
        Page(tag: "prompts", title: "Prompts", symbol: "text.bubble"),
        Page(tag: "writing", title: "Writing style", symbol: "pencil.and.list.clipboard"),
        Page(tag: "automations", title: "Automations", symbol: "clock.arrow.2.circlepath"),
        Page(tag: "integrations", title: "Integrations", symbol: "puzzlepiece.extension"),
        Page(tag: "connections", title: "Connect apps", symbol: "link"),
        Page(tag: "keys", title: "API keys", symbol: "key"),
        Page(tag: "voice", title: "Voice", symbol: SharedSymbols.microphone),
        Page(tag: "models", title: "Models", symbol: "square.stack.3d.down.right"),
        Page(tag: "meetings", title: "Meetings", symbol: "person.2.wave.2"),
        Page(tag: "usage", title: "Usage", symbol: "chart.bar"),
        Page(tag: "screen", title: "Screen", symbol: SharedSymbols.screen),
        Page(tag: "desktop", title: "Desktop agent", symbol: "cursorarrow.motionlines"),
        Page(tag: "devices", title: "Devices", symbol: "iphone.gen3"),
    ]
    static let sidebarWidth: CGFloat = 180
    /// The pages keep the width they had as tabs, beside the sidebar.
    static let width: CGFloat = sidebarWidth + 1 + 540

    static func page(_ tag: String) -> Page? { pages.first { $0.tag == tag } }

    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        // The chat background, as in the main window: the sidebar is glass over it and the pages' forms let it show.
        ZStack {
            ChatBackdrop()
            HStack(spacing: 0) {
                List(selection: Binding(get: { model.tab }, set: { if let tag = $0 { model.tab = tag } })) {
                    ForEach(Self.pages, id: \.tag) { page in
                        Label(page.title, systemImage: page.symbol)
                            .labelStyle(.ironPetSidebar)
                            .tag(page.tag)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .frame(width: Self.sidebarWidth)
                .padding(.top, SettingsHeader.height - 12)
                .background { Rectangle().fill(.ultraThinMaterial).opacity(IronPetGlass.strength).ignoresSafeArea() }
                Divider()
                VStack(spacing: 0) {
                    content
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            VStack(spacing: 0) {
                                SettingsHeader(title: Self.page(model.tab)?.title ?? "Settings")
                                KeychainAccessBanner(access: model.keychainAccess)
                            }
                        }
                    Divider()
                    footer
                }
                // A photo behind unfilled rows would hide their text; the built-in patterns are faint enough without it.
                .background { if store.config.chat.background == ChatBackground.customID { Rectangle().fill(.thinMaterial) } }
            }
        }
        .frame(width: Self.width)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder private var content: some View {
        switch model.tab {
        case "shortcuts": KeyboardShortcutsSettings(model: model)
        case "permissions": PermissionsSettings(model: model)
        case "memory": MemorySettings(model: model)
        case "inbox": InboxSettings(model: model)
        case "prompts": PromptsSettings(model: model)
        case "writing": WritingStyleSettings(model: model)
        case "automations": AutomationSettingsPage(model: model)
        case "connections": ConnectionsSettings(model: model)
        case "keys": APIKeysSettings()
        case "integrations": IntegrationsSettings(telegram: model.telegram)
        case "voice": VoiceSettings(model: model)
        case "models": ModelsSettings(model: model)
        case "meetings": MeetingSettings(model: model)
        case "usage": UsageSettings()
        case "screen": ScreenSettings(model: model)
        case "desktop": DesktopAgentSettings(model: model)
        case "devices": RemoteSettings(model: model)
        default: GeneralSettings(model: model)
        }
    }

    private var footer: some View {
        HStack {
            if let error = store.error {
                Label(error, systemImage: SharedSymbols.warning)
                    .foregroundStyle(.orange)
                    .font(.caption)
                    .lineLimit(2)
            }
            Spacer()
            Button("Open config.json") {
                if !FileManager.default.fileExists(atPath: Config.file.path) { try? store.config.save() }
                NSWorkspace.shared.open(Config.file)
            }
            .help("Every setting here lives in ~/.ironpet/config.json; edits apply within a few seconds.")
        }
        .padding(12)
    }
}

/// The page name in bold on a translucent bar, as tall as the title bar so it lines up with the window controls.
struct SettingsHeader: View {
    static let height: CGFloat = 38
    let title: String

    var body: some View {
        Text(title)
            .font(.title3.bold())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .frame(height: Self.height)
            .background(.ultraThinMaterial)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - General

/// The agent and model that write reply drafts, under the shortcut that starts them.
private struct ReplyDraftPickers: View {
    let spawner: ProcessSpawner
    @ObservedObject private var store = SettingsAPI.live
    @State private var installed: [ACPAgent] = []
    @State private var names = ""

    private var config: Config.ReplyDraft { store.config.replyDraft }

    /// The installed agents, plus the saved one so the picker never shows a blank.
    private var agents: [ACPAgent] {
        var list = installed
        if let id = config.agent, !list.contains(where: { $0.id == id }), let saved = AgentCatalog.agent(id: id) { list.append(saved) }
        return list
    }

    /// Claude Code's three aliases, any models the picked agent reported in the chat, and the saved id so it still shows.
    private var modelChoices: [ChatModel] {
        let agent = config.agent ?? "claude"
        var list = ChatAPI.cachedModels(forAgent: agent).map { ChatModel(id: $0.id, name: $0.name) }
        if agent == "claude" {
            for alias in ["haiku", "sonnet", "opus"] where !list.contains(where: { $0.id == alias }) { list.append(ChatModel(id: alias, name: alias.capitalized)) }
        }
        if let saved = config.model, saved != Config.ReplyDraft.defaultModel, !list.contains(where: { $0.id == saved }) {
            list.append(ChatModel(id: saved, name: saved))
        }
        return list
    }

    var body: some View {
        Picker("Reply draft agent", selection: Binding(get: { config.agent ?? "" }, set: setAgent)) {
            Text("Same as the chat").tag("")
            ForEach(agents) { agent in Text(agent.name).tag(agent.id) }
        }
        .task { installed = await ACPProbe.installed(spawner: spawner) }
        Picker("Reply draft model", selection: Binding(get: { config.model ?? "" },
                                                       set: { id in store.update { $0.replyDraft.model = id.isEmpty ? nil : id } })) {
            Text(Config.Memory.cheapModels[config.agent ?? "claude"].map { "Cheapest (\($0))" } ?? "Cheapest").tag("")
            Text("Default").tag(Config.ReplyDraft.defaultModel)
            ForEach(modelChoices, id: \.id) { Text($0.name).tag($0.id) }
        }
        .help("Without an agent, the active chat's agent writes the draft. Cheapest is Haiku for Claude Code and the agent's default for the others.")
        TextField("Names in chat apps", text: $names)
            .onAppear { names = config.myNames.joined(separator: ", ") }
            .onChange(of: names) { _, value in store.update { $0.replyDraft.myNames = value.split(separator: ",").map(String.init) } }
            .help("How you appear in Slack, Teams and other chats, separated by commas. Reply drafts are always written as you. Your Mac account name is always included.")
    }

    /// A model id from one agent means nothing to another, so a change clears it.
    private func setAgent(_ agent: String) {
        let picked = agent.isEmpty ? nil : agent
        store.update {
            if $0.replyDraft.agent != picked { $0.replyDraft.model = nil }
            $0.replyDraft.agent = picked
        }
    }
}

private struct GeneralSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live

    private var welcomeBackFooter: String {
        let minutes = Int(store.config.reminders.idleResetMinutes)
        return "When you come back after \(minutes) minute\(minutes == 1 ? "" : "s") away, \(store.config.pet.name) sums up what happened in one "
            + "bubble instead of the ones you missed. Built from what ironpet already knows on this Mac; nothing is sent anywhere. "
            + "The away time is set under Settings → Automations."
    }

    var body: some View {
        Form {
            if let records = model.agentRecords {
                PetsSection(api: records, gallery: model.pets, buildPet: model.actions.buildPet)
            } else {
                Section("Pets") { Text("Pets need the database, which is not available.").foregroundStyle(.secondary) }
            }
            ChatBackgroundSection()
            PasteLimitsSection()
            ClaudeAgentSection()
            BuiltinAgentSection()
            AgentProgramsSection(spawner: model.platform.processes)
            Section("Shortcuts") {
                ShortcutLink(title: "Open chat", id: "chat", model: model)
                ShortcutLink(title: "Ask about front window", id: "captureWindow", model: model)
                ShortcutLink(title: "Ask about a region", id: "captureRegion", model: model)
                ShortcutLink(title: "Fill this field", id: "replyDraft", model: model)
                ReplyDraftPickers(spawner: model.platform.processes)
                ShortcutLink(title: "Copy version", id: "copyVersion", model: model)
            }
            Section("App") {
                Picker("Appearance", selection: Binding(
                    get: { store.config.window.appearance }, set: { value in store.update { $0.window.appearance = value } })) {
                    Text("System").tag(Config.Window.systemAppearance)
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                Picker("Text size", selection: Binding(
                    get: { store.config.window.resolvedTextSize }, set: { value in store.update { $0.window.textSize = value.rawValue } })) {
                    ForEach(Config.Window.TextSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin))
                Toggle("Also show macOS notifications", isOn: Binding(get: { model.alsoSystemNotifications },
                                                                      set: { model.alsoSystemNotifications = $0 }))
                PermissionStatusLines(model: model, page: .general)
                Toggle("Auto-hide chat when not in focus", isOn: Binding(
                    get: { store.config.window.autoHide }, set: { on in store.update { $0.window.autoHide = on } }))
                Toggle("Show pet on screen", isOn: Binding(
                    get: { store.config.window.showPet }, set: { on in store.update { $0.window.showPet = on } }))
                Toggle("Keep pet always on top", isOn: Binding(
                    get: { store.config.window.keepOnTop }, set: { on in store.update { $0.window.keepOnTop = on } }))
                    .disabled(!store.config.window.showPet)
                Picker("Pet size", selection: Binding(
                    get: { store.config.window.resolvedPetSize }, set: { value in store.update { $0.window.petSize = value.rawValue } })) {
                    ForEach(Config.Window.PetSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .disabled(!store.config.window.showPet)
            }
            if let updates = model.updates { UpdatesSection(updates: updates) }
            Section {
                Toggle("Welcome back summary", isOn: Binding(
                    get: { store.config.welcomeBack.enabled }, set: { on in store.update { $0.welcomeBack.enabled = on } }))
            } footer: {
                Text(welcomeBackFooter)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Open sessions in", selection: Binding(get: { store.config.openIn },
                                                              set: { value in store.update { $0.openIn = value } })) {
                    Text("Auto (the app that started the session)").tag(Editors.auto)
                    ForEach(openChoices, id: \.bundleID) { Text($0.name).tag($0.bundleID) }
                }
            } footer: {
                Text("Where the Open button on a session takes you. Add more apps under \"editors\" in ~/.ironpet/config.json.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Track coding agents", isOn: Binding(
                    get: { store.config.integrations.trackAgents },
                    set: { on in store.update { $0.integrations.setTracking(on, found: HookInstaller.Agent.allCases.filter(\.isPresent)) } }))
                    .help("Off removes ironpet's hooks from every agent's config and hides the Agents section on the Mac and the iPhone.")
                ForEach(watchableAgents, id: \.self) { agent in
                    Toggle("Watch \(agent.displayName)", isOn: Binding(get: { store.config.integrations.watches(agent) },
                                                                     set: { on in store.update { $0.integrations.setWatches(on, agent) } }))
                        .disabled(!store.config.integrations.trackAgents)
                        .help(agent.watchNote ?? "Adds ironpet's hooks to \(agent.configFile.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                }
            } header: {
                Text("Watch sessions")
            } footer: {
                Text("Tracking off removes ironpet's hooks from every harness and hides the Agents section here and on the iPhone; your choices below return when you turn it on. Lists the harnesses found on this Mac. Watching adds ironpet's hooks to the harness's own config so \(store.config.pet.name) sees sessions you start yourself. Turning one off removes only ironpet's hooks; an existing file is backed up as *.ironpet-backup the first time. Codex asks you to trust new hooks in its /hooks screen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SkillsSettings()
        }
        .formStyle(.grouped)
        .permissionStatusRefresh(model, page: .general)
    }

    /// Agents found on this Mac, plus any already watched, so a switch never disappears while it is on.
    private var watchableAgents: [HookInstaller.Agent] {
        HookInstaller.Agent.allCases.filter { $0.isPresent || store.config.integrations.watches($0) }
    }

    /// Installed editors, plus the saved choice when that app is gone, so the picker never shows a blank.
    private var openChoices: [OpenTarget] {
        var choices = Editors.installed()
        let saved = store.config.openIn
        if saved != Editors.auto, !choices.contains(where: { $0.bundleID == saved }) {
            choices.append(OpenTarget(name: Editors.appName(saved) ?? saved, bundleID: saved))
        }
        return choices
    }
}

// MARK: - Voice

struct VoiceSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @State private var baseUrl = SettingsAPI.live.config.voice.baseUrl
    @State private var modelName = SettingsAPI.live.config.voice.model
    @State private var speechModel = SettingsAPI.live.config.speech.model
    @State private var testing = false
    @State private var testResult: (ok: Bool, text: String)?

    private var name: String { store.config.pet.name }

    var body: some View {
        Form {
            Section {
                Toggle("Voice notes", isOn: Binding(get: { store.config.voice.enabled },
                                                    set: { on in store.update { $0.voice.enabled = on } }))
                Group {
                    ShortcutLink(title: "Voice shortcut", id: "voice", model: model)
                    ShortcutLink(title: "Dictation shortcut", id: "dictation", model: model)
                    Toggle("Hold to talk", isOn: Binding(get: { store.config.voice.holdToTalk },
                                                         set: { on in store.update { $0.voice.holdToTalk = on } }))
                    Toggle("Remove filler words", isOn: Binding(get: { store.config.voice.removeFillerWords },
                                                                set: { on in store.update { $0.voice.removeFillerWords = on } }))
                }
                .disabled(!store.config.voice.enabled)
                PermissionStatusLines(model: model, page: .voice)
            } header: {
                Text("Talk to \(name)")
            } footer: {
                Text("Hold the shortcut or the chat's microphone button, speak, and let go. The text lands in the chat box, or is sent at once when \"Send voice notes automatically\" is on in the chat's menu. With Hold to talk off, press once to start and again to stop. Esc cancels. Remove filler words takes \"um\", \"uh\" and stutters out of the text.\n\nThe dictation shortcut works in any app: press it, speak, and press it again (or Enter) to type the transcript where the cursor is. Esc cancels and types nothing. Text goes in through Accessibility. When the app has no Accessibility text field, as in many terminals, ironpet pastes it with Cmd+V and puts your clipboard back afterwards. Password fields never get text. When the app does not read the paste, the transcript stays on the clipboard. It needs Accessibility and Microphone access.\n\nChoose Fn for dictation in Settings → Keyboard shortcuts to hold the Fn (globe) key to talk and let go to type; a quick tap starts dictation and a second tap stops it. Fn is read through Input Monitoring, which macOS asks for only when you choose Fn. ironpet only listens for Fn and never blocks it, so Fn with another key and the emoji picker keep working. Turn the Globe key's own action off in System Settings > Keyboard if it opens the emoji picker on a tap.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SpokenReplySettings(voiceAPI: model.voice)
            SpokenMessageSettings(model: model)
            WordListSection()
            OnDeviceVoiceSection(settings: model)
            if OnDeviceVoiceSection.showsServer(provider: store.config.voice.provider) {
            Section {
                TextField("Base URL", text: $baseUrl)
                    .onSubmit(saveServer)
                    .onChange(of: baseUrl) { saveServer() }
                TextField("Transcription model", text: $modelName)
                    .onSubmit(saveServer)
                    .onChange(of: modelName) { saveServer() }
                TextField("Speech model", text: $speechModel)
                    .onSubmit(saveServer)
                    .onChange(of: speechModel) { saveServer() }
                APIKeyPicker(use: .voice, label: "API key")
                LabeledContent("Connection") {
                    HStack {
                        if testing { ProgressView().controlSize(.small) }
                        Button("Test connection", action: testConnection).disabled(testing)
                    }
                }
                if let testResult {
                    Text(testResult.text)
                        .font(.caption)
                        .foregroundStyle(testResult.ok ? Color.green : Color.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Server")
            } footer: {
                Text("One OpenAI-style server does both: /audio/transcriptions for voice notes and /audio/speech for replies. ironpet ships no models. While voice notes are off, nothing is sent except a reply you read with its speaker button; with a remote server, recordings and reply text leave your Mac. The key is one of the keys in Settings, API keys. For mlx-audio with Kokoro, run: uvx --from \"mlx-audio[server]\" --with \"misaki[en]\" mlx_audio.server")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            }
        }
        .formStyle(.grouped)
        .permissionStatusRefresh(model, page: .voice)
    }

    private func saveServer() {
        store.update {
            $0.voice.baseUrl = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.voice.model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.speech.model = speechModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Sends one second of a quiet tone: enough to prove the URL, key and model are accepted without needing speech.
    private func testConnection() {
        saveServer()
        testing = true
        testResult = nil
        let transcriber = Transcriber(baseURL: baseUrl, model: modelName, apiKey: model.voiceKey.load(), timeout: 30)
        Task {
            do {
                let text = try await transcriber.transcribe(wav: Self.testClip)
                testResult = (true, text.isEmpty ? "Connected. The server accepted the test clip." : "Connected. The server replied: \"\(text)\"")
            } catch {
                testResult = (false, error.localizedDescription)
            }
            testing = false
        }
    }

    static let testClip = VoiceAPICheck.testClip
}

/// The spoken replies section of the Voice page: the voice, speed and Preview. The speech model is under Server.
private struct SpokenReplySettings: View {
    let voiceAPI: VoiceAPI?
    @ObservedObject private var store = SettingsAPI.live
    @State private var voices: [String] = []
    @State private var previewing = false
    @State private var result: (ok: Bool, text: String)?
    /// Used when Settings is rendered without the app, so Preview still has something to play through.
    @State private var fallback = VoiceAPI.standalone(settings: .live)

    private var voice: Binding<String> {
        Binding(get: { store.config.speech.voice }, set: { name in store.update { $0.speech.voice = name } })
    }

    /// The server's voices plus the saved one, so a voice that is not listed still shows.
    private var voiceChoices: [String] {
        voices.contains(store.config.speech.voice) ? voices : [store.config.speech.voice] + voices
    }

    var body: some View {
        Section {
            if voices.isEmpty {
                TextField("Voice", text: voice)
            } else {
                Picker("Voice", selection: voice) {
                    ForEach(voiceChoices, id: \.self) { Text(Synthesizer.label(for: $0)).tag($0) }
                }
            }
            LabeledContent("Speed") {
                HStack {
                    Slider(value: Binding(get: { store.config.speech.speed }, set: { v in store.update { $0.speech.speed = v } }),
                           in: Config.Speech.speedRange, step: 0.1)
                    Text(String(format: "%.1f×", store.config.speech.speed))
                        .monospacedDigit().frame(width: 36, alignment: .trailing)
                }
            }
            LabeledContent("Preview") {
                HStack {
                    if previewing {
                        ProgressView().controlSize(.small)
                        Button("Stop") { (voiceAPI ?? fallback).stop() }
                    } else {
                        Button("Preview", action: preview)
                    }
                }
            }
            if let result {
                Text(result.text)
                    .font(.caption)
                    .foregroundStyle(result.ok ? Color.green : Color.red)
                    .textSelection(.enabled)
            }
        } header: {
            Text("\(store.config.pet.name) talks back")
        } footer: {
            Text("In voice mode, ironpet reads the whole reply to each message you say, sentence by sentence as it is written, and tells the agent to keep it very brief. The agent narrates its progress in short lines, and each message it writes while it works is read as soon as it is complete. Replies to typed or dictated messages are not read until you press a reply's speaker button, which reads the whole reply with the same voice, speed and speech model. Nothing is read during calls and meeting recordings. Esc, the button or your next message stops it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: "\(store.config.voice.enabled) \(store.config.voice.provider.rawValue) \(store.config.voice.baseUrl) \(store.config.speech.model) \(store.config.speech.onDeviceModel.rawValue)") {
            // Only with voice on: opening the page must not contact the server. Waits for typing to pause, so
            // every keystroke in the model field doesn't ask the server either.
            guard store.config.voice.enabled else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            let list = await (voiceAPI ?? fallback).voices()
            if !Task.isCancelled { voices = list }
        }
    }

    /// Speaks one line with the saved settings, so a server that cannot speak shows up now and not after the next reply.
    private func preview() {
        previewing = true
        result = nil
        let api = voiceAPI ?? fallback
        let line = "Hi, I'm \(store.config.pet.name). This is how I'll read your replies."
        Task {
            do {
                try await api.preview(line)
                result = (true, "The server spoke the preview.")
            } catch is CancellationError {
                result = nil
            } catch {
                result = (false, error.localizedDescription)
            }
            previewing = false
        }
    }
}

/// The spoken messages section of the Voice page: the shortcut that records a message for the chat.
private struct SpokenMessageSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject private var wake = WakeWordController.shared.listener
    /// A per-Mac switch for finding out why the phrase is not recognized. It is not part of the config file.
    @AppStorage("wakeWordDebug") private var showLastHeard = false

    private var settings: Config.VoiceMode { store.config.voiceMode }

    var body: some View {
        Section {
            ShortcutLink(title: "Spoken message shortcut", id: "voiceMode", model: model)
            Toggle("Start by saying \"Hey \(store.config.pet.name)\"", isOn: Binding(get: { settings.wakeWord },
                                                                                  set: { on in store.update { $0.voiceMode.wakeWord = on } }))
                .disabled(!store.config.voice.enabled)
            if settings.wakeWord, let line = wake.status.summary(petName: store.config.pet.name) {
                HStack {
                    Text(line).font(.caption).foregroundStyle(wake.status.isUnavailable ? .orange : .secondary)
                    if wake.status.isUnavailable {
                        Button("Try again") { WakeWordController.shared.listener.retry() }
                    }
                }
            }
            if settings.wakeWord {
                Toggle("Show what the wake word heard", isOn: $showLastHeard)
                if showLastHeard {
                    Text(wake.lastHeard.map { "Last heard: \($0)" } ?? "Nothing heard yet.")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Stepper(value: Binding(get: { settings.endPauseSeconds }, set: { value in store.update { $0.voiceMode.endPauseSeconds = value } }),
                    in: Config.VoiceMode.endPauseRange, step: 0.5) {
                Text("Send the message after \(settings.endPauseSeconds, specifier: "%.1f") s of silence")
            }
            Toggle("Speak job updates", isOn: Binding(get: { settings.speakJobUpdates },
                                                      set: { on in store.update { $0.voiceMode.speakJobUpdates = on } }))
        } header: {
            Text("Talk to the chat")
        } footer: {
            Text("Hey \(store.config.pet.name) starts the same conversation without the shortcut. The microphone stays open while it waits, so the macOS microphone indicator is on. The phrase is found on this Mac with the on-device speech model, which needs to be downloaded in Settings → Models, and nothing is saved or sent anywhere before it. It ends after \(settings.silenceSeconds) s with nothing said, plays a short sound and listens for the phrase again. It pauses during calls, meeting recordings and a locked screen, and needs voice notes on. Press the shortcut and talk. When you stop, or press it again, what you said is sent to the chat as a message, in the same conversation as the messages you type. After the reply, and after \(store.config.pet.name) has read it aloud, it listens again until you press Esc or the pill's button. The microphone is off while the reply is written and read, and pressing the shortcut while \(store.config.pet.name) speaks stops it and listens. It needs voice notes on, since the same server transcribes it, and it doesn't listen during calls and meeting recordings. Control+Shift+V is Paste and Match Style in many apps; choose another shortcut here if that matters to you. Jobs the chat starts while a reply is being read aloud say when they are done, failed or need an OK, unless no speech model is set.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Meetings

/// The Keep recordings choice. It is logged for sync, so changing it here changes it on every device.
struct KeepRecordingsSection: View {
    let meetings: MeetingsAPI
    @State private var keep: KeepRecordings

    init(meetings: MeetingsAPI) {
        self.meetings = meetings
        _keep = State(initialValue: meetings.keepRecordings)
    }

    var body: some View {
        Section {
            Picker("Keep recordings", selection: Binding(get: { keep }, set: { keep = $0; meetings.keepRecordings = $0 })) {
                ForEach(KeepRecordings.allCases) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("settings-keep-recordings")
        } footer: {
            Text("Each device deletes the audio of a meeting this long after it started. The meeting, its transcript and its summary stay. A meeting with no transcript yet keeps its audio. The choice syncs to your other devices, and each one applies it to its own audio.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct MeetingSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @State private var testing = false
    @State private var enableError: String?
    /// True after macOS refused calendar access when the user turned room suggestions on, so the Calendars line stays in view.
    @State private var roomRefused = false
    @State private var installedAgents: [ACPAgent] = []

    private var meetings: Config.Meetings { store.config.meetings }

    /// The installed agents, plus the saved one so the picker never shows a blank.
    private var agents: [ACPAgent] {
        var list = installedAgents
        if !list.contains(where: { $0.id == meetings.summaryAgent }), let saved = AgentCatalog.agent(id: meetings.summaryAgent) { list.append(saved) }
        return list
    }

    /// Models the agent reported the last time it ran in the chat. An agent that never ran there has none yet.
    private var models: [ChatModel] {
        ChatAPI.cachedModels(forAgent: meetings.summaryAgent).map { ChatModel(id: $0.id, name: $0.name) }
    }

    var body: some View {
        Form {
            if let meeting = model.meeting { SpeakerLabelSection(meetings: meeting) }
            Section {
                Toggle("Meeting transcripts", isOn: Binding(get: { meetings.enabled }, set: setEnabled))
                    .disabled(testing)
                PermissionStatusLines(model: model, page: .meetings, only: [.microphone, .screenRecording, .accessibility])
                if testing {
                    HStack { ProgressView().controlSize(.small); Text("Testing the voice server…").font(.caption) }
                }
                if let enableError {
                    Text(enableError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            } footer: {
                Text("Off by default. Turning it on needs a voice server under Settings → Voice that passes Test connection. When on, \"Start meeting transcript\" appears in the pet's menu. It records your microphone as Me and one app's audio as Them, sends both to that server in chunks, and keeps the audio and transcript in ~/.ironpet/meetings. macOS asks for Screen & System Audio Recording the first time you start one. \"Record meeting in the room\" in the same menu records only your microphone, like a voice recorder, and tells the speakers apart by voice, so it needs no Screen & System Audio Recording access. Tell everyone on the call or in the room.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.config.voice.provider == .onDevice {
                Section {
                    ModelPicker(purpose: .speechToText, page: "meetings", settings: model)
                } header: {
                    Text("Transcription model")
                } footer: {
                    Text("Meetings use the same speech-to-text model as dictation, voice notes and voice mode, so changing it here changes it there. Downloads and the full list are under Models.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Offer to record calls", isOn: Binding(
                    get: { meetings.offerToRecordCalls }, set: { on in store.update { $0.meetings.offerToRecordCalls = on } }))
                    .disabled(!meetings.enabled)
            } footer: {
                Text(PetCopy.callRecordingFooter(store.config.pet.name))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Suggest recording room meetings", isOn: Binding(get: { meetings.suggestRoomRecordings }, set: setRoomSuggestions))
                    .disabled(!meetings.enabled)
                PermissionStatusLines(model: model, page: .meetings, alsoShow: roomRefused ? [.calendars] : [], only: [.calendars])
            } footer: {
                Text(PetCopy.calendarNotesFooter(store.config.pet.name))
                    .font(.caption).foregroundStyle(.secondary)
            }
            MicIgnoreSection()
            SpeakerSettings(meetings: model.meeting, settings: model)
            if let meeting = model.meeting { KeepRecordingsSection(meetings: meeting) }
            Section("Summary") {
                Toggle("Summarize automatically when a meeting ends", isOn: Binding(
                    get: { meetings.autoSummary }, set: { on in store.update { $0.meetings.autoSummary = on } }))
                Picker("Summary harness", selection: Binding(get: { meetings.summaryAgent }, set: setAgent)) {
                    ForEach(agents) { agent in Text(agent.name).tag(agent.id) }
                }
                Picker("Summary model", selection: Binding(get: { meetings.summaryModel ?? "" },
                                                          set: { id in store.update { $0.meetings.summaryModel = id.isEmpty ? nil : id } })) {
                    Text("Default").tag("")
                    ForEach(modelChoices, id: \.id) { Text($0.name).tag($0.id) }
                }
                if models.isEmpty {
                    Text("The model list fills in after this harness has run once in the chat. Default uses the harness's own choice.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Show bubbles for meeting action items", isOn: Binding(
                    get: { store.config.tasks.meetingSuggestionBubbles },
                    set: { on in store.update { $0.tasks.meetingSuggestionBubbles = on } }))
                    .disabled(!store.config.tasks.meetingSuggestions)
            } footer: {
                Text("Whether the action items marked as yours reach the Inbox is set in Settings → Inbox, under Add from meetings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ShortcutLink(title: "Start or stop", id: "meeting", model: model)
            } footer: {
                Text("No shortcut is set by default, and none is registered while meeting transcripts are off. Pressing it starts the app picker, or stops a meeting that is recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                EmptyView()
            } footer: {
                Text("When a meeting ends, the transcript is sent to the summary harness, which only gets the meeting folder and has every permission request refused: it can read the transcript and answer, and it cannot change files or run commands. ironpet writes summary.md itself. The server, model and key are the ones under Voice.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .permissionStatusRefresh(model, page: .meetings, alsoShow: roomRefused ? [.calendars] : [])
        .task { installedAgents = await ACPProbe.installed(spawner: model.platform.processes) }
    }

    /// The model list plus the saved id, so a model that left the list still shows.
    private var modelChoices: [ChatModel] {
        var list = models
        if let saved = meetings.summaryModel, !list.contains(where: { $0.id == saved }) { list.append(ChatModel(id: saved, name: saved)) }
        return list
    }

    private func setAgent(_ agent: String) {
        // A model id from one agent means nothing to the other.
        store.update {
            if $0.meetings.summaryAgent != agent { $0.meetings.summaryModel = nil }
            $0.meetings.summaryAgent = agent
        }
    }

    /// Turning room suggestions on asks for calendar access, and stays off when the user refuses.
    private func setRoomSuggestions(_ on: Bool) {
        roomRefused = false
        guard on else {
            store.update { $0.meetings.suggestRoomRecordings = false }
            return
        }
        Task {
            if await EventKitCalendar.requestAccess() {
                store.update { $0.meetings.suggestRoomRecordings = true }
            } else {
                roomRefused = true
            }
        }
    }

    /// Turning meetings on sends the voice settings' test clip first, so a wrong URL or key shows up here and not in
    /// the middle of a call.
    private func setEnabled(_ on: Bool) {
        guard on else {
            enableError = nil
            store.update { $0.meetings.enabled = false }
            return
        }
        let voice = store.config.voice
        let transcriber = Transcriber.configured(voice, apiKey: model.voiceKey.load(), timeout: 30)
        testing = true
        enableError = nil
        Task {
            do {
                _ = try await transcriber.transcribe(wav: VoiceSettings.testClip)
                store.update { $0.meetings.enabled = true }
            } catch {
                enableError = "Not turned on. Voice failed its test: \(error.localizedDescription)"
            }
            testing = false
        }
    }
}

/// The "Recognise speakers in meetings" section: the toggle, the one-time model download and the stored voices.
struct SpeakerSettings: View {
    let meetings: MeetingsAPI?
    /// For `--render-previews`: shows the locked notice with no store behind it.
    var previewLocked = false
    /// For `--render-previews`: shows the unreadable-voices notice with no store behind it.
    var previewUnreadable: Int?
    /// For the "Manage models" link. Nil in preview renders.
    var settings: SettingsModel?
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject private var models = SpeakerModels.shared
    @State private var voices: [StoredVoice] = []
    @State private var locked = false
    @State private var confirmForgetAll = false
    @State private var renaming: String?
    @State private var draft = ""
    @State private var renameError: String?
    @State private var unreadable = 0
    @State private var enteringKey = false
    @State private var keyDraft = ""
    @State private var keyError: String?

    var body: some View {
        Section {
            Toggle("Recognise speakers in meetings", isOn: Binding(
                get: { store.config.meetings.recogniseSpeakers }, set: setEnabled))
            if store.config.meetings.recogniseSpeakers {
                status
                ManageModelsButton(page: "meetings", settings: settings)
            }
            if locked {
                HStack {
                    Text("Voices are locked. ironpet is waiting for Keychain access to the voice key.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Try again") { reload() }.controlSize(.small)
                }
            }
            if unreadable > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(VoiceKeyCopy.unreadable(unreadable)).font(.caption).foregroundStyle(.secondary)
                    Text(VoiceKeyCopy.steps).font(.caption).foregroundStyle(.secondary)
                    Button("Enter voice key") { keyDraft = ""; keyError = nil; enteringKey = true }.controlSize(.small)
                        .accessibilityIdentifier("voice-key-enter")
                }
            }
            if !voices.isEmpty {
                ForEach(voices) { voice in
                    HStack {
                        if renaming == voice.id {
                            TextField("Name", text: $draft).onSubmit { commitRename(voice) }
                            Button("Save") { commitRename(voice) }.controlSize(.small)
                            Button("Cancel") { renaming = nil; renameError = nil }.controlSize(.small)
                        } else {
                            Text(voice.name)
                            Text("\(Int(voice.seconds / 60)) min of speech").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Rename") { draft = voice.name; renameError = nil; renaming = voice.id }.controlSize(.small)
                        }
                        Button("Forget this voice") { try? meetings?.forgetVoice(voice.id); reload() }.controlSize(.small)
                    }
                }
            }
            if let renameError { Text(renameError).font(.caption).foregroundStyle(.red) }
            if meetings?.hasVoiceFile == true || !voices.isEmpty {
                Button("Copy voice key") { copyVoiceKey() }
                    .help("Copies the key that opens the stored voices, to enter it on another computer.")
                    .accessibilityIdentifier("voice-key-copy")
            }
            Button("Forget all voices", role: .destructive) { confirmForgetAll = true }
                .disabled(voices.isEmpty && meetings?.hasVoiceFile != true)
                .confirmationDialog("Forget all voices?", isPresented: $confirmForgetAll, titleVisibility: .visible) {
                    Button("Forget all voices", role: .destructive) { meetings?.forgetAllVoices(); reload() }
                } message: {
                    Text(VoiceKeyCopy.forgetAll(unreadable: unreadable))
                }
        } footer: {
            Text("Splits the other side of a call into speakers. After a meeting ironpet asks who each unnamed voice is, and recognises named voices in later meetings. Voiceprints are biometric data. Each device keeps them in its own encrypted store, with a key in its Keychain. Named voices sync to the devices you have paired with this Mac and nowhere else, and forgetting a voice forgets it on those devices too. The people recognised have not consented, so tell them. Turning this on downloads about 21 MB of models once.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear(perform: reload)
        .sheet(isPresented: $enteringKey) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Enter voice key").font(.headline)
                Text(VoiceKeyCopy.steps).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField("Paste the voice key", text: $keyDraft).textFieldStyle(.roundedBorder)
                if let keyError { Text(keyError).font(.caption).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { enteringKey = false }
                    Button("Open voices") { enterKey() }.keyboardShortcut(.defaultAction).disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20).frame(width: 420)
        }
        .task(id: locked) {
            // Watches the state without reading voices, so a denied dialog is not asked again every second.
            while locked, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if meetings?.voicesLocked != true { reload() }
            }
        }
    }

    private func commitRename(_ voice: StoredVoice) {
        Task {
            do {
                try await meetings?.renameVoice(voice.id, to: draft)
                renaming = nil
                renameError = nil
            } catch {
                renameError = (error as? APIError)?.message ?? error.localizedDescription
            }
            reload()
        }
    }

    @ViewBuilder private var status: some View {
        switch models.state {
        case .notDownloaded:
            Text("Models not downloaded").font(.caption).foregroundStyle(.secondary)
        case .downloading(let fraction):
            HStack { ProgressView(value: fraction).frame(maxWidth: 160); Text("Downloading models, \(Int(fraction * 100))%").font(.caption) }
        case .ready:
            Text("Ready").font(.caption).foregroundStyle(.green)
        case .failed(let message):
            HStack {
                Text("Download failed: \(message)").font(.caption).foregroundStyle(.red).textSelection(.enabled)
                Button("Try again") { models.prepare() }.controlSize(.small)
            }
        }
    }

    private func setEnabled(_ on: Bool) {
        store.update { $0.meetings.recogniseSpeakers = on }
        if on { models.prepare() }
    }

    private func reload() {
        voices = meetings?.voiceprints() ?? []
        locked = previewLocked || meetings?.voicesLocked == true
        unreadable = previewUnreadable ?? meetings?.unreadableVoices ?? 0
    }

    private func copyVoiceKey() {
        guard let key = meetings?.voiceKeyText() else { renameError = "The voice key is not available now."; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    private func enterKey() {
        switch meetings?.enterVoiceKey(keyDraft) {
        case .opened, .installed: enteringKey = false
        case .notAKey: keyError = "That is not a voice key. Copy it again on the other computer."
        case .sameKey: keyError = "This computer uses that key already."
        case .wrongKey: keyError = "That key opens none of the voices here. Copy the key from the computer the voices came from."
        case .unavailable, .none: keyError = "The voice key could not be stored."
        }
        reload()
    }
}

// MARK: - Integrations

struct IntegrationsSettings: View {
    let telegram: TelegramBridge
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        Form {
            IntegrationAccordion(
                title: "MCP sign-ins",
                status: .init(label: store.config.integrations.shareMCPSignIns ? "On" : "Off",
                              color: store.config.integrations.shareMCPSignIns ? .green : .secondary),
                isOn: Binding(
                    get: { store.config.integrations.shareMCPSignIns },
                    set: { on in
                        if on, !IntegrationsSettings.confirmMCPSharing() { return }
                        store.update { $0.integrations.shareMCPSignIns = on }
                    })
            ) {
                Text("Cursor stores MCP sign-ins per folder. With this on, your MCP OAuth tokens are copied into each folder you chat in, so you sign in once. Relies on an internal Cursor file format.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TelegramIntegration(bridge: telegram)
        }
        .formStyle(.grouped)
    }

    /// Asks before turning on MCP sign-in sharing, since it copies OAuth tokens. True to go ahead.
    @MainActor static func confirmMCPSharing() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Share MCP sign-ins across folders?"
        alert.informativeText = """
            Cursor stores MCP sign-ins per folder. With this on, before each chat ironpet copies your \
            signed-in MCP servers' OAuth tokens from ~/.cursor/projects/*/mcp-auth.json into the chat's folder, \
            so you only sign in once. The tokens stay on this Mac, but any folder you chat in gets them. This \
            relies on an internal Cursor file format.
            """
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Pasted text

private struct PasteLimitsSection: View {
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        Section {
            LabeledContent("Over this many characters") {
                NumberField(value: Binding(get: { store.config.chat.pasteAttachmentChars },
                                           set: { v in store.update { $0.chat.pasteAttachmentChars = v } }),
                            range: Config.Chat.pasteCharsRange, label: "Characters")
            }
            LabeledContent("Over this many lines") {
                NumberField(value: Binding(get: { store.config.chat.pasteAttachmentLines },
                                           set: { v in store.update { $0.chat.pasteAttachmentLines = v } }),
                            range: Config.Chat.pasteLinesRange, label: "Lines")
            }
        } header: {
            Text("Pasted text")
        } footer: {
            Text("Pasting more than either limit adds the text to the chat as a pasted-text.txt attachment. The pet still reads all of it. Characters: \(Config.Chat.pasteCharsRange.lowerBound) to \(Config.Chat.pasteCharsRange.upperBound). Lines: \(Config.Chat.pasteLinesRange.lowerBound) to \(Config.Chat.pasteLinesRange.upperBound).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// One field per installed agent for the program ironpet runs. Empty means the agent's own command on the login-shell PATH.
private struct AgentProgramsSection: View {
    let spawner: ProcessSpawner
    @ObservedObject private var store = SettingsAPI.live
    @State private var installed: [ACPAgent] = []

    private var agents: [ACPAgent] {
        let configured = AgentCatalog.all.filter { !$0.builtin && ACPAgent.configuredProgram(for: $0.id, programs: store.config.chat.agentPrograms) != nil }
        return AgentCatalog.all.filter { agent in !agent.builtin && (installed.contains { $0.id == agent.id } || configured.contains { $0.id == agent.id }) }
    }

    var body: some View {
        Section {
            ForEach(agents) { agent in
                let value = store.config.chat.agentPrograms[agent.id] ?? ""
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent(agent.name) {
                        TextField("", text: Binding(
                            get: { value },
                            set: { text in store.update { $0.chat.agentPrograms[agent.id] = text } }),
                            prompt: Text(agent.command))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 260).accessibilityLabel("\(agent.name) program")
                    }
                    if !value.trimmingCharacters(in: .whitespaces).isEmpty, agent.executable(programs: store.config.chat.agentPrograms) == nil {
                        Text("\"\(value.trimmingCharacters(in: .whitespaces))\" is not an executable. Chats with \(agent.name) will fail until you fix or clear it.")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }
        } header: {
            Text("Agent programs")
        } footer: {
            Text("The program ironpet runs for each agent. Leave a field empty to use the default, shown as the placeholder. Enter a command name on your login-shell PATH or an absolute path. New chats use the change; running chats keep their program.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { installed = await ACPProbe.installed(spawner: spawner) }
    }
}

/// A whole-number field that keeps the value inside `range`: typing a number outside it snaps back on Return or when focus leaves.
private struct NumberField: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let label: String
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 80)
            .focused($focused)
            .onAppear { text = String(value) }
            .onSubmit(commit)
            .onChange(of: focused) { if !focused { commit() } }
            .onChange(of: value) { if !focused { text = String(value) } }
            .accessibilityLabel(label)
    }

    private func commit() {
        let digits = text.filter(\.isNumber)
        // Digits too long for an Int still mean "too big", so clamp to the top instead of reverting.
        let parsed = digits.isEmpty ? value : (Int(digits) ?? range.upperBound)
        let clamped = min(range.upperBound, max(range.lowerBound, parsed))
        if clamped != value { value = clamped }
        text = String(clamped)
    }
}

// MARK: - Chat background

private struct ChatBackgroundSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @State private var message: String?

    private var current: String { store.config.chat.background }

    var body: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], alignment: .leading, spacing: 12) {
                choice(ChatBackground.defaultID, "Default")
                ForEach(ChatBackground.builtIns) { choice($0.id, $0.name) }
                choice(ChatBackground.customID, "Custom image…")
            }
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
        } header: {
            Text("Chat background")
        } footer: {
            Text("Shown behind the messages. A custom image is copied into ~/.ironpet/backgrounds and scaled to fill the panel.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func choice(_ id: String, _ title: String) -> some View {
        let selected = current == id
        return Button { pick(id) } label: {
            VStack(spacing: 4) {
                ZStack {
                    if id == ChatBackground.customID, !(selected && store.config.chat.customImage != nil) {
                        Color.primary.opacity(0.06)
                        Image(systemName: "photo.badge.plus").font(.system(size: 18)).foregroundStyle(.secondary)
                    } else {
                        ChatBackgroundView(id: id, customFile: store.config.chat.customImage, scale: 0.45)
                    }
                }
                .frame(width: 76, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15),
                                                                         lineWidth: selected ? 2.5 : 1))
                Text(title).font(.caption).lineLimit(1).foregroundStyle(selected ? Color.primary : Color.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) background")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func pick(_ id: String) {
        message = nil
        guard id == ChatBackground.customID else { try? PetAPI.live.selectBackground(SelectBackgroundRequest(id: id)); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an image for the chat background"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PetAPI.live.importBackground(url)
        } catch {
            message = (error as? APIError)?.message ?? error.localizedDescription
        }
    }
}

/// The "Never treat as a call" list: apps whose microphone use is dictation or an assistant, not a call. It applies to call
/// offers and to holding back spoken replies, so it works with meeting transcripts off.
struct MicIgnoreSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @StateObject private var model: MicIgnoreModel
    @State private var error: String?

    init() {
        let store = SettingsAPI.live
        _model = StateObject(wrappedValue: MicIgnoreModel(
            entries: { store.config.meetings.ignoredMicApps },
            save: { list in store.update { $0.meetings.ignoredMicApps = list } }))
    }

    var body: some View {
        Section {
            if model.rows.isEmpty {
                Text("No apps added.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.rows) { row in
                HStack {
                    Image(nsImage: Self.icon(for: row)).resizable().frame(width: 20, height: 20)
                    Text(row.title).help(row.bundleID)
                    Spacer()
                    Button { model.remove(row.bundleID) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Count this app as a call again")
                }
            }
            Button("Add app…", action: pickApp)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Never treat as a call")
        } footer: {
            Text("Apps here never count as holding the microphone for a call: ironpet makes no call offer for them and still speaks replies while they listen. Add dictation apps this way. Siri, Apple dictation and voice control, and Wispr Flow are always ignored. Choosing an app also covers its helper processes.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private static func icon(for row: MicIgnoreModel.Row) -> NSImage {
        if let url = row.app?.url { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Choose an app that ironpet should never treat as a call."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        error = model.add(appAt: url)?.message
    }
}


// MARK: - Updates

/// Settings → General → Updates. Dev builds show why the controls are off instead of hiding them.
private struct UpdatesSection: View {
    @ObservedObject var updates: UpdateController
    @ObservedObject private var store = SettingsAPI.live

    private var status: String {
        switch updates.state {
        case .off(let reason): return reason
        case .idle: return updates.lastChecked.map { "Up to date. Last checked \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "Not checked yet."
        case .checking: return "Checking…"
        case .ready(let version): return "ironpet \(version) is downloaded and installs when nothing is running, or when you click Restart."
        case .failed(let message): return "The last check failed: \(message)"
        }
    }

    var body: some View {
        let off = updates.disabledReason != nil
        Section {
            LabeledContent("Version", value: updates.appVersion.version + (updates.appVersion.isDev ? " dev" : ""))
            Toggle("Check for updates automatically", isOn: Binding(
                get: { store.config.updates.checkAutomatically }, set: { on in store.update { $0.updates.checkAutomatically = on } }))
                .disabled(off)
            Toggle("Download and install updates automatically", isOn: Binding(
                get: { store.config.updates.installAutomatically }, set: { on in store.update { $0.updates.installAutomatically = on } }))
                .disabled(off || !store.config.updates.checkAutomatically)
            HStack {
                Button("Check now") { updates.checkNow() }.disabled(off || !updates.canCheck)
                if updates.isReady { Button("Restart and update") { updates.installNow() } }
            }
        } header: {
            Text("Updates")
        } footer: {
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
    }
}
