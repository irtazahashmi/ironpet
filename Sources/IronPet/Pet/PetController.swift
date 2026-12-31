import AppKit
import Combine
import IronPetCore
import IronPetMacServer
import SwiftUI

/// Owns the floating panel and maps session state to the pet's mood.
@MainActor
final class PetController: NSObject {
    /// The share of the sprite cell the pet covers, from Settings > General > Pet size. Medium is 0.6.
    static var scale: CGFloat { CGFloat(ConfigStore.shared.config.window.resolvedPetSize.scale) }

    /// The pet window's size at the current Pet size setting.
    static func windowSize(scale: CGFloat? = nil) -> CGSize {
        let scale = scale ?? Self.scale
        return CGSize(width: Atlas.cell.width * scale, height: Atlas.cell.height * scale)
    }

    /// The frame after a size change: the new size, with the bottom-right corner where it was, which is the corner nearest the Dock.
    static func resizedFrame(_ frame: CGRect, to size: CGSize) -> CGRect {
        CGRect(x: frame.maxX - size.width, y: frame.minY, width: size.width, height: size.height)
    }

    /// Takes the Pet size setting: resizes the window and its view in place, and saves where the pet now stands.
    func applySize() {
        let size = Self.windowSize()
        guard panel.frame.size != size else { return }
        panel.setFrame(Self.resizedFrame(panel.frame, to: size), display: true)
        view.setFrameSize(size)
        view.needsDisplay = true
        saveOrigin()
    }
    static let sleepAfter: TimeInterval = 10 * 60
    /// The agent this pet belongs to. Agent 1 keeps the saved position and sprite it always had.
    let agentID: String
    /// The sprite sheet of a pet other than agent 1's. Agent 1's comes from `config.json`.
    private var spritePath: String?

    let panel: NSPanel
    private var pointerBusyToken: NSObjectProtocol?
    private(set) var view: PetView
    private let store: SessionStore
    private let signals: SignalStore
    /// The alerts the window shows. Falls back to one over `signals`.
    var alerts: AlertsAPI?
    /// The sessions the window shows. Falls back to one over `store`.
    var agents: AgentsAPI?
    private lazy var fallbackAgents = AgentsAPI(store: store)
    private var agentList: AgentsAPI { agents ?? fallbackAgents }
    private lazy var fallbackAlerts = AlertsAPI(store: signals)
    private var alertList: AlertsAPI { alerts ?? fallbackAlerts }
    /// Internal so tests can read which section a click opened.
    let windowModel = IronPetWindowModel()
    private var builtWindow: IronPetPanel?
    /// Built on first use, so it gets the stores the app hands over after `init`.
    var window: IronPetPanel {
        if let builtWindow { return builtWindow }
        let window = makeWindow()
        builtWindow = window
        return window
    }
    private var lastActivity = Date()
    private var lastTick = Date()
    private var nudge: (mood: PetMood, until: Date)?
    private var nudgeGeneration = 0
    private var cancellables: Set<AnyCancellable> = []
    private var changeTokens: [ChangeToken] = []

    /// This pet's agent's name, for the menu. Nil for agent 1, whose name is the pet's name in the settings.
    var agentName: String?
    var extraMenuItems: () -> [NSMenuItem] = { [] }
    var onRefresh: ((PetMood) -> Void)?
    var chatMood: () -> PetMood? = { nil }
    /// A voice conversation's mood, which wins over agents, alerts and nudges while it runs.
    var voiceMood: () -> PetMood? = { nil }
    var onChatToggle: (() -> Void)?
    /// Set on a pet whose chat is a row in agent 1's window. Every request to show a window goes to the host, so this pet never builds
    /// a window of its own.
    var host: WindowHost?
    /// A pet's row was picked in the sidebar of this pet's window.
    var onSelectPet: ((String) -> Void)?
    /// Called when the user clicks this pet, so the app can make its agent the active one.
    var onSelected: (() -> Void)?
    /// True while this pet's agent is the active one and more than one pet is on screen.
    var isHighlighted: Bool {
        get { view.isHighlighted }
        set { view.isHighlighted = newValue }
    }
    /// "Ask Ghost" on an alert: open the chat with this prompt ready to send.
    var onAsk: ((String) -> Void)?
    var onCapture: ((_ region: Bool) -> Void)?
    /// The Notifications section. Set before the window first opens.
    var notifications: NotificationsModel? {
        didSet { notifications?.opener = notificationOpener() }
    }
    /// The Tasks section's list. Falls back to an empty list.
    var tasks: TasksAPI?
    var dashboards: DashboardsAPI?
    /// The Automations section. Set before the window first opens.
    var settings: SettingsModel?
    /// The Settings row at the bottom of the sidebar: opens the Settings window.
    var onSettings: (() -> Void)?
    /// Opens Settings on the Screen tab.
    var onScreenSettings: (() -> Void)?
    /// Opens Settings on the Memory tab.
    var onMemorySettings: (() -> Void)?
    /// The Chat section's session and the Transcripts section's meetings. Set before the window first opens.
    var chat: ChatSession?
    /// The chat API the window draws. Set with `chat`.
    var chatModel: ChatViewModel?
    var meetingsAPI: MeetingsAPI?
    /// The Timeline section's content. Set before the window first opens.
    var journal: JournalTimelineModel?
    /// Sends the Timeline's summary request to the chat.
    var onJournalSummary: ((String) -> Void)?
    /// The Time section's content. Set before the window first opens.
    var review: ReviewAPI? {
        didSet { windowModel.timeShown = review != nil }
    }
    /// The Needs you list in the Inbox. Set before the window first opens.
    var needsYou: NeedsYouAPI?
    /// "Ask Ghost" on a meeting: attach these files in the chat.
    /// The Chat section came on screen or left it (another section, or the window closed).
    var onChatShown: ((Bool) -> Void)?
    /// The window closed, by Esc, a close button or ⌘W, or because ironpet lost focus off Chat.
    var onWindowClosed: (() -> Void)?
    private var chatShown = false
    /// The pet whose chat was on screen when `chatShown` last changed.
    private var shownAgent = AgentOwner.defaultID
    /// ironpet's window or region capture is running; the window does not auto-hide or come back meanwhile.
    var isCapturing = false
    /// "Tell Ghost…" in the Tasks section: send this text to the chat.
    var onTellGhost: ((String) -> Void)?
    /// A task's thread link: open that chat thread.
    var onOpenThread: ((String) -> Void)?
    /// A task's session link that is not a watched agent session (those jump to their terminal or editor here).
    var onOpenSession: ((String) -> Void)?
    /// A background job's row or bubble: open its thread in the chat.
    var onOpenJob: (String) -> Void = { _ in }
    var onRecordingClick: (() -> Void)? {
        didSet { view.onRecordingClick = onRecordingClick }
    }

    /// The red Recording button on the pet, shown while a meeting runs and its bubble is hidden.
    func setRecording(_ state: PetView.Recording) {
        view.recording = state
    }

    /// `agentID` and `sprite` make the pet of another agent: it has its own sprite and its own saved place, and without one it stands
    /// `offsetX` points left of the default place so it does not cover agent 1's pet.
    init(store: SessionStore, signals: SignalStore, agentID: String = AgentOwner.defaultID, sprite: String? = nil, offsetX: Double = 0) {
        self.store = store
        self.signals = signals
        self.agentID = agentID
        self.spritePath = sprite
        let size = Self.windowSize()
        let isDefault = agentID == AgentOwner.defaultID
        let view = PetView(atlas: isDefault ? Atlas.loadDefault() : Atlas.loadDefault(sprite: sprite), size: size)
        let panel = NSPanel(contentRect: CGRect(origin: Self.savedOrigin(size: size, agentID: agentID, offsetX: offsetX), size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.contentView = view
        self.view = view
        self.panel = panel
        OwnWindowRegistry.shared.register(panel, name: "pet", role: .passThrough)
        super.init()
        syncKeepOnTop()
        // The helper's own clicks go through the pet to the app below it (part AS): the panel ignores the mouse while they run.
        pointerBusyToken = NotificationCenter.default.addObserver(forName: .desktopPointerBusyChanged, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { if let self { Self.applyPointerBusy(note.object as? Bool == true, to: self.panel) } }
        }

        view.onClick = { [weak self] in self?.handleClick() }
        view.onBadgeClick = { [weak self] in self?.handleBadgeClick() }
        view.onDragEnded = { [weak self] in self?.saveOrigin() }
        view.contextMenu = { [weak self] in self?.makeMenu() ?? NSMenu() }

        // The signals fire before the stores change, so the pet reads them one main-actor turn later.
        changeTokens = [
            store.changes.observe { [weak self] in
                DispatchQueue.main.async {
                    self?.lastActivity = Date()
                    self?.refreshMood()
                }
            },
            signals.changes.observe { [weak self] in
                DispatchQueue.main.async { self?.refreshMood() }
            },
        ]
    }

    /// The pet takes the mouse (it is clicked and dragged) except while the helper's own pointer events run.
    static func applyPointerBusy(_ busy: Bool, to panel: NSPanel) {
        if panel.ignoresMouseEvents != busy { panel.ignoresMouseEvents = busy }
    }

    func show() {
        panel.orderFrontRegardless()
        refreshMood()
        view.onNeedsTick?()
    }

    func hide() {
        if zoomTimer != nil {
            zoomTimer?.invalidate()
            zoomTimer = nil
            panel.setFrameOrigin(zoomHome)
        }
        panel.orderOut(nil)
    }

    /// Advances the pet and returns the seconds until it needs the next tick. The sleep threshold is checked here, on every tick.
    func tick() -> TimeInterval {
        let now = Date()
        let state = view.tick(now.timeIntervalSince(lastTick))
        lastTick = now
        if view.mood == .idle, now.timeIntervalSince(lastActivity) > Self.sleepAfter { refreshMood() }
        return PetFrameClock.nextDelay(state)
    }

    /// The pet needs a tick soon: a new mood, a drag, or the window it follows changed. Set by the app, which owns the timer.
    var onNeedsTick: (() -> Void)? {
        get { view.onNeedsTick }
        set { view.onNeedsTick = newValue }
    }

    /// Time since the last tick restarts, so a pet that was hidden does not skip frames when it shows again.
    func resetTickClock() { lastTick = Date() }

    var isWindowVisible: Bool { builtWindow?.isVisible ?? false }
    /// The window model that decides what is on screen: agent 1's for a pet that has a host.
    private var shownModel: IronPetWindowModel { host?.model ?? windowModel }
    private var isShownWindowVisible: Bool { host?.isVisible() ?? isWindowVisible }
    /// The agent whose chat is the page on screen, nil when the window is closed or shows another section.
    var chatOnScreen: String? { isShownWindowVisible && shownModel.section == .chat ? shownModel.chatAgentID : nil }
    /// The chat composer's frame in screen coordinates while this pet's own window shows a chat. A hosted pet has no window of its own.
    var composerFrame: CGRect? { chatOnScreen == nil ? nil : builtWindow?.composerScreenFrame }
    /// Whether this pet's chat is the page on screen.
    var isChatVisible: Bool {
        guard isShownWindowVisible, shownModel.section == .chat else { return false }
        return host == nil || shownModel.chatAgentID == agentID
    }
    var windowNumber: Int { builtWindow?.windowNumber ?? 0 }
    /// Shows the window on `agent`'s chat. Agent 1's controller owns the window, so this is called on it.
    func showChat(of agent: String) {
        windowModel.open(pet: agent)
        showWindow(.chat)
    }

    /// Whether this pet has built a window of its own. A pet with a `host` never does.
    var hasBuiltWindow: Bool { builtWindow != nil }

    func snapshotWindow(to url: URL) -> Bool { builtWindow?.snapshot(to: url) ?? false }

    func closeWindow() { builtWindow?.close() }

    /// For `/test/window`.
    var windowState: [String: Any] {
        ["visible": isWindowVisible, "section": windowModel.section.rawValue, "agentsTracked": windowModel.agentsTracked,
         "focusNotification": windowModel.focusNotification ?? "", "focusMeeting": windowModel.focusMeeting ?? ""]
    }

    /// Lists or hides the Agents row: the device tracks coding agents.
    func setAgentsTracked(_ tracked: Bool) {
        if windowModel.agentsTracked != tracked { windowModel.agentsTracked = tracked }
    }

    func jump(to session: AgentSession) {
        if let job = Job.id(fromSessionKey: session.id) {
            store.acknowledge(session.id)
            return onOpenJob(job)
        }
        builtWindow?.close()
        SourceJumper.jump(to: session)
        store.acknowledge(session.id)
    }

    /// Plays moods one after another over the current one (drinking, stretching, a "done" jump).
    func nudge(_ moods: [PetMood], each duration: TimeInterval = 4) {
        nudgeGeneration += 1
        playNudge(moods[...], each: duration, generation: nudgeGeneration)
    }

    private func playNudge(_ moods: ArraySlice<PetMood>, each duration: TimeInterval, generation: Int) {
        guard generation == nudgeGeneration else { return }
        guard let first = moods.first else { nudge = nil; return refreshMood() }
        nudge = (first, Date().addingTimeInterval(duration))
        lastActivity = Date()
        refreshMood()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.playNudge(moods.dropFirst(), each: duration, generation: generation)
        }
    }

    /// What the pet shows now, for `PetAPI.state` and the `pet.mood` event.
    private(set) var state = PetState(mood: PetMood.idle.rawValue, badge: 0)
    /// Where `pet.mood` is published for API clients.
    weak var events: APIEventBus?

    private func shown(_ mood: PetMood, badge: Int) {
        view.show(mood, badge: badge)
        let next = PetState(mood: mood.rawValue, badge: badge)
        guard next != state else { return }
        state = next
        events?.publish(.petMood, id: next.mood)
    }

    /// What the desktop agent is doing. The pet plays one of its own animations for it and stays where it is.
    private var desktopPresence: DesktopPresence = .idle

    func setDesktopPresence(_ presence: DesktopPresence) {
        guard presence != desktopPresence else { return }
        desktopPresence = presence
        refreshMood()
    }

    /// A short squash of the pet's view for desktop mode turning on or off. The window does not move (`DesktopPetReaction.movesPet`).
    func squash() { view.squash() }

    func refreshMood() {
        if let desktop = DesktopPetReaction.mood(for: desktopPresence) {
            lastActivity = Date()
            shown(desktop, badge: 0)
            onRefresh?(view.mood)
            return
        }
        if let voice = voiceMood() {
            lastActivity = Date()
            shown(voice, badge: 0)
            onRefresh?(view.mood)
            return
        }
        if let nudge, nudge.until > Date() {
            shown(nudge.mood, badge: 0)
            onRefresh?(view.mood)
            return
        }
        nudge = nil
        let summary = store.summary
        let watched: PetMood? = summary.status == .idle ? nil : summary.status.mood
        let alerts = signals.summary
        let chat = chatMood()
        if chat != nil { lastActivity = Date() }
        if let mood = [watched, alerts?.mood, chat].compactMap({ $0 }).max(by: { Self.urgency($0) < Self.urgency($1) }) {
            let badge = (mood == watched ? summary.count : 0) + (mood == alerts?.mood ? alerts?.count ?? 0 : 0)
            shown(mood, badge: badge)
        } else {
            let sleepy = Date().timeIntervalSince(lastActivity) > Self.sleepAfter
            shown(sleepy ? .sleeping : .idle, badge: 0)
        }
        onRefresh?(view.mood)
    }

    private static func urgency(_ mood: PetMood) -> Int {
        [.idle, .sleeping, .listening, .working, .done, .failed, .needsInput].firstIndex(of: mood) ?? 0
    }

    /// A click on the pet's body always opens the chat, whatever needs attention.
    func handleClick() {
        lastActivity = Date()
        onSelected?()
        if let onChatToggle {
            onChatToggle()
        } else if let builtWindow, builtWindow.isVisible, windowModel.section == .chat {
            toggleWindow()
        } else {
            showWindow(.chat)
        }
    }

    /// A click on the number badge opens the section the number counts, as `needingAttention` picks it.
    func handleBadgeClick() {
        lastActivity = Date()
        if let host { return host.show(nil) }
        let target = IronPetSection.needingAttention(agents: agentList, alerts: alertList, tasks: taskList)
        if let builtWindow, builtWindow.isVisible, windowModel.section == target {
            toggleWindow()
        } else {
            showWindow(nil)
        }
    }

    private func toggleWindow() {
        if let builtWindow, builtWindow.isVisible {
            builtWindow.close()
            refreshMood()
        } else {
            showWindow(nil)
        }
    }

    /// Opens the window on the section it last showed, as Cmd+Tab and the Dock icon do.
    func reopenWindow() { showWindow(shownModel.section) }

    /// Opens the ironpet window on `section`, or on whatever needs attention when nil. Switches the section when it is
    /// already open.
    func showWindow(_ section: IronPetSection?) {
        lastActivity = Date()
        if let host { return host.show(section) }
        let tracked = windowModel.agentsTracked
        windowModel.section = section?.opened(agentsTracked: tracked)
            ?? IronPetSection.needingAttention(agents: agentList, alerts: alertList, tasks: taskList, agentsTracked: tracked)
        settings?.refresh()
        NSApp.activate()
        window.show()
        refreshMood()
    }

    /// Whether `window.keepOnTop` is on. Read by `syncKeepOnTop()`.
    var keepOnTopEnabled: () -> Bool = { SettingsAPI.live.config.window.keepOnTop }

    /// Re-reads `window.keepOnTop`, so a change in Settings applies to the live pet without a restart.
    func syncKeepOnTop() {
        Self.applyKeepOnTop(keepOnTopEnabled(), to: panel)
    }

    /// On, a pet panel floats above other apps and follows to every Space, full-screen ones included. Off, it is a normal
    /// window that other apps can cover and that stays on its own Space. The pet's bubbles use the same two states.
    static func applyKeepOnTop(_ keepOnTop: Bool, to panel: NSPanel) {
        panel.level = keepOnTop ? .floating : .normal
        panel.collectionBehavior = keepOnTop ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary] : [.managed, .ignoresCycle]
    }

    /// A bubble was clicked: show the Notifications page with this entry open.
    func openNotification(_ id: String) {
        if host != nil {
            // A notification about this pet's chat: the window comes up with this pet selected, and it becomes the active agent.
            onSelected?()
            shownModel.select(pet: agentID)
        }
        shownModel.focusNotification = id
        showWindow(.notifications)
    }

    private func notificationOpener() -> NotificationLinkOpener {
        var opener = NotificationLinkOpener()
        opener.openThread = { [weak self] id in self?.onOpenThread?(id) }
        opener.openSession = { [weak self] id in
            guard let self else { return }
            if let session = store.sessions[id] { return jump(to: session) }
            onOpenSession?(id)
        }
        opener.openTask = { [weak self] _ in self?.shownModel.section = .inbox }
        opener.openAlert = { [weak self] _ in self?.shownModel.section = .alerts }
        return opener
    }

    private func syncChat() {
        let agent = windowModel.chatAgentID
        guard isChatVisible != chatShown || (chatShown && agent != shownAgent) else { return }
        chatShown = isChatVisible
        shownAgent = agent
        onChatShown?(chatShown)
    }

    private var taskList: TasksAPI { tasks ?? Self.noTasks }
    private var dashboardList: DashboardsAPI { dashboards ?? .unavailable }

    /// UserDefaults key of this pet's window frame: agent 1 uses the plain key, the others add their agent id.
    private var frameKey: String {
        agentID == AgentOwner.defaultID ? IronPetPanel.defaultFrameKey : "\(IronPetPanel.defaultFrameKey).\(agentID)"
    }

    private func makeWindow() -> IronPetPanel {
        let actions = SessionActions(
            onAsk: { [weak self] prompt in self?.onAsk?(prompt) },
            onTrick: { [weak self] trick in
                // Bubbles are hidden while this window is open.
                if trick == .speak { self?.window.close() }
                self?.perform(trick)
            },
            onTellGhost: { [weak self] text in self?.onTellGhost?(text) },
            onOpenThread: { [weak self] id in self?.onOpenThread?(id) },
            onOpenSession: { [weak self] id in
                guard let self else { return }
                if let session = store.sessions[id] { return jump(to: session) }
                onOpenSession?(id)
            },
            onSettings: { [weak self] in self?.onSettings?() },
            onSelectPet: { [weak self] id in self?.onSelectPet?(id) },
            onScreenSettings: { [weak self] in self?.onScreenSettings?() },
            onMemorySettings: { [weak self] in self?.onMemorySettings?() },
            onJournalSummary: { [weak self] text in self?.onJournalSummary?(text) })
        let window = IronPetPanel(model: windowModel, session: chatModel, selectedSession: { [weak self] in
            self?.windowModel.selectedChat(fallback: self?.chatModel)
        }, frameKey: frameKey, content: IronPetWindowView(
            model: windowModel, agents: agentList, alerts: alertList, tasks: taskList, dashboards: dashboardList, notifications: notifications ?? .empty, chat: chatModel,
            meetings: meetingsAPI, settings: settings, journal: journal, review: review, needsYou: needsYou, actions: actions))
        window.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            syncChat()
            if !visible { refreshMood() }
        }
        window.onClose = { [weak self] in self?.windowModel.closeCount += 1; self?.onWindowClosed?() }
        window.autoHideEnabled = { SettingsAPI.live.config.window.autoHide }
        window.isCapturing = { [weak self] in self?.isCapturing ?? false }
        windowModel.$section
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncChat()
                self?.refreshMood()
            }
            .store(in: &cancellables)
        windowModel.$chatAgentID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncChat() }
            .store(in: &cancellables)
        return window
    }

    /// Stands in until the app hands over its store, so the tab shows its empty state instead of failing.
    private static let noTasks = TasksAPI(store: TaskStore(database: Database.open(path: nil, migrations: TaskStore.migrations).database))

    /// Reloads the sprite sheet after `pet.sprite` changes.
    func reloadAtlas(sprite: String? = nil) {
        if agentID == AgentOwner.defaultID {
            view.setAtlas(Atlas.loadDefault())
        } else {
            spritePath = sprite ?? spritePath
            view.setAtlas(Atlas.loadDefault(sprite: spritePath))
        }
    }

    @objc private func showAgents(_ sender: Any?) { showWindow(.agents) }
    @objc private func showChat(_ sender: Any?) { onChatToggle?() }
    @objc private func captureWindow(_ sender: Any?) { onCapture?(false) }
    @objc private func captureRegion(_ sender: Any?) { onCapture?(true) }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let config = SettingsAPI.live.config
        let name = agentName ?? config.pet.name
        for (title, shortcut, action) in [("Chat with \(name)", config.hotkeys.chat, #selector(showChat(_:))),
                                          ("Ask about front window", config.hotkeys.captureWindow, #selector(captureWindow(_:))),
                                          ("Ask about a region", config.hotkeys.captureRegion, #selector(captureRegion(_:)))] {
            // The hotkeys go to agent 1 until agents own devices, so another agent's pet does not show them.
            let label = (agentID == AgentOwner.defaultID ? Shortcut.display(shortcut) : nil).map { "\(title)  \($0)" } ?? title
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if windowModel.agentsTracked {
            let agents = NSMenuItem(title: "Show agents", action: #selector(showAgents(_:)), keyEquivalent: "")
            agents.target = self
            menu.addItem(agents)
        }
        menu.addItem(tricksMenuItem())
        menu.addItem(.separator())
        extraMenuItems().forEach(menu.addItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ironpet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        ShortcutKeys.bind(quit, to: "app.quit")
        menu.addItem(quit)
        return menu
    }

    // MARK: Tricks

    /// Things Ghost does on request, from the right-click "Actions" menu. The names are `PetTrick`, which the server shares.
    typealias Trick = PetTrick

    private static let sayings = [
        "Winter is coming. So is your deploy.",
        "The night is dark and full of merge conflicts.",
        "I've been watching your agents. They're fine. Mostly.",
        "A direwolf never forgets a failing test.",
        "Did you drink water? I did.",
        "Ship it.",
        "Have you tried turning it off and on again?",
        "Your code looks great today.",
        "I like it up here, on top of all your windows.",
        "Need a hand? Click me and I'm all ears.",
        "My watch has ended. Just kidding, it never ends.",
        "Awoo.",
    ]

    /// Shows a bubble from Ghost.
    var onSay: ((String) -> Void)?

    private func tricksMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        for trick in Trick.allCases {
            if trick == .stretch || trick == .speak { submenu.addItem(.separator()) }
            let item = NSMenuItem(title: trick.rawValue, action: #selector(performTrick(_:)), keyEquivalent: "")
            item.representedObject = trick.rawValue
            item.target = self
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Actions", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func performTrick(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let trick = Trick(rawValue: raw) else { return }
        perform(trick)
    }

    func perform(_ trick: Trick) {
        switch trick {
        case .wave: nudge([.listening], each: 2)
        case .jump: nudge([.done], each: 2.5)
        case .dance: nudge([.done, .listening, .done, .stretching, .done], each: 1.4)
        case .zoomies: zoomies()
        case .stretch: nudge([.stretching], each: 4)
        case .drink: nudge([.drinking], each: 3.5)
        case .code: nudge([.working], each: 5)
        case .ask: nudge([.needsInput], each: 4)
        case .sulk: nudge([.failed], each: 4)
        case .nap: nudge([.sleeping], each: 6)
        case .speak:
            nudge([.listening], each: 2)
            onSay?(Self.sayings.randomElement()!)
        }
    }

    private var zoomTimer: Timer?
    private var zoomHome = CGPoint.zero
    private var zoomLegs: [CGFloat] = []

    /// Runs out toward the roomier side and back a couple of times, then lands where he started.
    private func zoomies() {
        if zoomTimer == nil { zoomHome = panel.frame.origin }
        let screen = panel.screen?.visibleFrame ?? .zero
        let roomLeft = zoomHome.x - screen.minX, roomRight = screen.maxX - (zoomHome.x + panel.frame.width)
        let side: CGFloat = roomLeft > roomRight ? -1 : 1
        let reach = min(220, max(roomLeft, roomRight) - 10)
        zoomLegs = [side * reach, 0, side * reach * 0.6, 0]
        lastActivity = Date()
        zoomTimer?.invalidate()
        zoomTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.zoomStep() }
        }
    }

    private func zoomStep() {
        guard let leg = zoomLegs.first else {
            zoomTimer?.invalidate()
            zoomTimer = nil
            panel.setFrameOrigin(zoomHome)
            nudge([.done], each: 2)
            return
        }
        let x = panel.frame.origin.x, target = zoomHome.x + leg
        if abs(target - x) < 1 {
            zoomLegs.removeFirst()
            return
        }
        let step = max(-7, min(7, target - x))
        panel.setFrameOrigin(CGPoint(x: x + step, y: zoomHome.y))
        view.run(direction: step > 0 ? 1 : -1)
    }

    func applySavedOrigin() {
        let size = panel.frame.size
        panel.setFrameOrigin(Self.savedOrigin(size: size, agentID: agentID, offsetX: 0))
    }

    private func saveOrigin() {
        let origin = Config.Point(x: Double(panel.frame.origin.x), y: Double(panel.frame.origin.y))
        let isDefault = agentID == AgentOwner.defaultID
        let id = agentID
        ConfigStore.shared.update { config in
            if isDefault {
                config.pet.origin = origin
            } else {
                config.pet.agentOrigins[id] = origin
            }
        }
    }

    private static func savedOrigin(size: CGSize, agentID: String, offsetX: Double) -> CGPoint {
        let pet = ConfigStore.shared.config.pet
        let saved = agentID == AgentOwner.defaultID ? pet.origin : pet.agentOrigins[agentID]
        if let saved, saved.isFinite {
            let point = CGPoint(x: saved.x, y: saved.y)
            if NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -size.width / 2, dy: -size.height / 2).contains(point) }) {
                return point
            }
        }
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGPoint(x: screen.maxX - size.width - 40 - offsetX, y: screen.minY + 40)
    }
}
/// Agent 1's window as another pet sees it: what is on screen, and the one way to ask for something else.
@MainActor
struct WindowHost {
    let model: IronPetWindowModel
    let isVisible: () -> Bool
    /// Shows the window on `section`, or on whatever needs attention when nil. The pet that asked is selected when the section is Chat.
    let show: (IronPetSection?) -> Void

    /// The host of `agent`'s pet: agent 1's window `main`. A request for the chat (or no section) goes to `openChat`, which selects the
    /// agent and shows its chat. Any other section opens in `main`.
    static func hosted(by main: PetController, agent: String, openChat: @escaping (String) -> Void) -> WindowHost {
        WindowHost(model: main.windowModel, isVisible: { main.isWindowVisible }, show: { section in
            if section == nil || section == .chat { openChat(agent) } else { main.showWindow(section) }
        })
    }
}

extension PetTrick {
    var symbol: String {
        switch self {
        case .wave: return "hand.wave.fill"
        case .jump: return "arrow.up.circle.fill"
        case .dance: return "music.note"
        case .zoomies: return "hare.fill"
        case .stretch: return "figure.flexibility"
        case .drink: return "drop.fill"
        case .code: return "laptopcomputer"
        case .ask: return "questionmark.circle.fill"
        case .sulk: return "cloud.rain.fill"
        case .nap: return "moon.zzz.fill"
        case .speak: return "text.bubble.fill"
        }
    }
}
