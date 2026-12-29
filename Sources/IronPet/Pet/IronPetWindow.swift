import AppKit
import IronPetKit
import IronPetCore
import SwiftUI

/// A page of the ironpet window, in sidebar order.
enum IronPetSection: String, CaseIterable, Identifiable {
    case chat, agents, alerts, notifications, inbox, transcripts, screen, actions, automations, memory, timeline, time
    /// A user-defined dashboard. Never a row of its own: each dashboard is a `SidebarRow` with this section and its own id, and
    /// `IronPetWindowModel.dashboardID` says which one is open.
    case dashboard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "Chat"
        case .agents: return "Agents"
        case .alerts: return "Alerts"
        case .notifications: return "Notifications"
        case .inbox: return "Inbox"
        case .transcripts: return "Transcripts"
        case .screen: return "Screen"
        case .actions: return "Actions"
        case .automations: return "Automations"
        case .memory: return "Memory"
        case .timeline: return "Timeline"
        case .time: return "Time"
        case .dashboard: return "Dashboard"
        }
    }

    var symbol: String {
        switch self {
        case .chat: return SharedSymbols.chat
        case .agents: return SharedSymbols.agents
        case .alerts: return SharedSymbols.alerts
        case .notifications: return "tray"
        case .inbox: return SharedSymbols.tasks
        case .transcripts: return SharedSymbols.meetings
        case .screen: return SharedSymbols.screen
        case .actions: return "sparkles"
        case .automations: return SharedSymbols.automations
        case .memory: return SharedSymbols.memory
        case .timeline: return "calendar.day.timeline.left"
        case .time: return "clock"
        case .dashboard: return "square.grid.2x2"
        }
    }

    /// The sections the sidebar lists, in order. Chat, Transcripts and Automations need their backing object.
    /// Agents is listed only while the device tracks agents. This filters the available sections and leaves the user's own
    /// hide choice in `SidebarLayout` alone, so turning tracking on again brings back what they had.
    static func shown(chat: Bool, transcripts: Bool, automations: Bool,
                      notifications: Bool = true, agents: Bool = true, time: Bool = false, timeline: Bool = true) -> [IronPetSection] {
        allCases.filter {
            $0 != .dashboard && ($0 != .chat || chat) && ($0 != .transcripts || transcripts) && ($0 != .automations || automations)
                && ($0 != .notifications || notifications) && ($0 != .agents || agents) && ($0 != .time || time)
                && ($0 != .timeline || timeline)
        }
    }

    /// The section to open when `section` was asked for: Chat in place of Agents while tracking is off, so no link, bubble or
    /// shortcut lands on an empty Agents page.
    func opened(agentsTracked: Bool) -> IronPetSection {
        self == .agents && !agentsTracked ? .chat : self
    }

    /// The section the keys `pressed` plus 1 to 9 select: the Nth row of `sections`. `configured` is the modifier set from Settings
    /// (⌘ by default); nil means the shortcut is off. Nil for any other modifiers, ⌘0, any other key, or a digit past the last row.
    static func forShortcut(_ characters: String?, pressed: KeyCombo.Modifiers = .command, configured: KeyCombo.Modifiers? = .command,
                            in sections: [IronPetSection]) -> IronPetSection? {
        guard let configured, pressed == configured, let characters, characters.count == 1, let digit = Int(characters),
              (1...9).contains(digit), digit <= sections.count else { return nil }
        return sections[digit - 1]
    }

    /// The shortcut that selects this section, such as "⌘4"; nil past the ninth row or while the shortcut is off.
    func shortcutLabel(in sections: [IronPetSection], modifiers: KeyCombo.Modifiers? = .command) -> String? {
        guard let modifiers, let index = sections.firstIndex(of: self), index < 9 else { return nil }
        return "\(modifiers.symbols)\(index + 1)"
    }

    /// The tooltip of a sidebar row or rail icon: the name and its ⌘N shortcut.
    func hint(in sections: [IronPetSection], modifiers: KeyCombo.Modifiers? = .command) -> String {
        guard let shortcut = shortcutLabel(in: sections, modifiers: modifiers) else { return title }
        return "\(title) (\(shortcut))"
    }

    /// Agents that need the user win; otherwise alerts when there are some and no agent is working, then the Inbox when it
    /// has items.
    @MainActor static func needingAttention(agents: AgentsAPI, alerts: AlertsAPI, tasks: TasksAPI, agentsTracked: Bool = true) -> IronPetSection {
        guard agentsTracked else {
            if !alerts.alerts.isEmpty { return .alerts }
            return tasks.suggestions.isEmpty ? .chat : .inbox
        }
        if agents.sessions.contains(where: { $0.status == .needsInput || $0.status == .failed }) { return .agents }
        let idle = agents.sessions.allSatisfy { $0.status != .running }
        if !alerts.alerts.isEmpty, idle { return .alerts }
        if idle, !tasks.suggestions.isEmpty { return .inbox }
        return .agents
    }
}

/// One pet the window lists: the agent, the name and sprite its row shows, its chat, and the mood of that chat.
struct WindowPet: Identifiable {
    let agentID: String
    /// Nil for agent 1, whose name and sprite follow the pet set in Settings.
    var name: String?
    var avatar: AvatarSprite?
    let model: ChatViewModel
    var mood: PetMood?

    var id: String { agentID }
}

@MainActor
final class IronPetWindowModel: ObservableObject {
    static let sidebarCollapsedKey = "ironpetSidebarCollapsed"
    static let sidebarWidthKey = "ironpetSidebarWidth"
    /// The expanded sidebar is 156 to 300 pt wide, 156 by default. At 156 the longest row ("Transcripts" or
    /// "Automations") fits with a badge.
    static let minSidebarWidth: CGFloat = 156
    static let maxSidebarWidth: CGFloat = 300
    /// The rail is as wide as the row of traffic lights: they span x 9 to 69, so it keeps the same 9 pt on the right.
    static let railWidth: CGFloat = 78
    /// Dragging the sidebar's edge below this width collapses it to the rail (halfway between rail and minimum);
    /// dragging a rail past it expands the sidebar.
    static let snapWidth: CGFloat = (railWidth + minSidebarWidth) / 2

    /// The width the sidebar has while the edge is dragged: where the pointer is, between the rail and the maximum.
    static func dragWidth(start: CGFloat, delta: CGFloat) -> CGFloat {
        min(max(start + delta, railWidth), maxSidebarWidth)
    }

    /// Whether a sidebar of this width shows the rail instead of the rows.
    static func showsRail(atWidth width: CGFloat) -> Bool { width < snapWidth }

    @Published var section: IronPetSection = .chat
    /// The agent whose chat the Chat section shows. Agent 1 until the user picks another pet.
    @Published private(set) var chatAgentID = AgentOwner.defaultID
    /// The pets the window lists, agent 1 first. One entry gives the plain Chat row, two or more give a row each.
    @Published private(set) var pets: [WindowPet] = []
    /// The dashboard shown while `section` is `.dashboard`.
    @Published var dashboardID: String?
    /// The dashboard whose icon picker is open, from the sidebar's context menu.
    @Published var editingDashboard: String?
    /// Which page of the Time section opens, and a review to open in full. Previews set them.
    var timePage: TimeFormat.Page = .time
    var timeReview: String?
    /// Whether the Time section is listed. On once the app has a time ledger to show.
    @Published var timeShown = false {
        didSet { if !timeShown, section == .time { section = .chat } }
    }
    /// Whether this device tracks coding agents. Off hides the Agents row and leaves the page.
    @Published var agentsTracked = true {
        didSet { if !agentsTracked, section == .agents { section = .chat } }
    }
    /// A notification a bubble opened. The Notifications page expands it, then clears it.
    @Published var focusNotification: String?
    @Published var focusMeeting: String?
    /// An inbox item a memory page's Inbox list opened. The Inbox page opens it, then clears this.
    @Published var focusInboxItem: String?
    /// Counts window closes. The Inbox ends its visit when it changes.
    @Published var closeCount = 0
    /// True when the sidebar shows only the section icons. Saved, so it survives closing the window and restarting.
    @Published var sidebarCollapsed: Bool {
        didSet {
            defaults.set(sidebarCollapsed, forKey: Self.sidebarCollapsedKey)
            clearRailTip()
        }
    }
    /// Width of the expanded sidebar; what the user last dragged it to. Saved.
    @Published var sidebarWidth: CGFloat {
        didSet { defaults.set(Double(sidebarWidth), forKey: Self.sidebarWidthKey) }
    }
    /// The order of the sidebar's sections and the ones the user hid. Saved on this Mac.
    @Published private(set) var layout: SidebarLayout {
        didSet { layout.save(to: defaults) }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        layout = SidebarLayout(defaults: defaults)
        sidebarCollapsed = defaults.bool(forKey: Self.sidebarCollapsedKey)
        let saved = defaults.double(forKey: Self.sidebarWidthKey)
        sidebarWidth = saved == 0 ? Self.minSidebarWidth : min(max(CGFloat(saved), Self.minSidebarWidth), Self.maxSidebarWidth)
    }

    func toggleSidebar() { sidebarCollapsed.toggle() }

    /// Replaces the listed pets. A selected pet that is gone leaves the window on agent 1's chat, in the same section.
    func setPets(_ list: [WindowPet]) {
        pets = list
        chatAgentID = AgentPetSet.selection(current: chatAgentID, among: list.map(\.agentID))
    }

    /// Updates each listed pet's mood, which its row's dots follow. A pet that is not listed is ignored.
    func setMoods(_ moods: [String: PetMood?]) {
        var next = pets
        for index in next.indices { if let mood = moods[next[index].agentID] { next[index].mood = mood } }
        if next.map(\.mood) != pets.map(\.mood) { pets = next }
    }

    /// Shows a pet's chat. An agent that is not listed opens agent 1's.
    func open(pet agentID: String) {
        chatAgentID = AgentPetSet.selection(current: agentID, among: pets.map(\.agentID))
        section = .chat
    }

    /// Makes a pet the one whose chat the Chat page shows, without leaving the page that is open.
    func select(pet agentID: String) {
        chatAgentID = AgentPetSet.selection(current: agentID, among: pets.map(\.agentID))
    }

    /// Whether the sidebar lists a row for each pet.
    var listsPets: Bool { pets.count > 1 }

    /// The chat the Chat section shows: the selected pet's, or `fallback` when no pets are listed.
    func selectedChat(fallback: ChatViewModel?) -> ChatViewModel? {
        pets.first { $0.agentID == chatAgentID }?.model ?? fallback
    }

    /// Whether the action picker (the search over every action) is open over the window.
    @Published var actionPickerOpen = false
    /// What the picker's actions call outside the window. `AppDelegate` sets it.
    var pickerActions = PickerAppActions()
    /// Opens the chat's find bar. The panel sets it.
    var findInChat: () -> Void = {}

    func toggleActionPicker() { actionPickerOpen.toggle() }

    // MARK: Sidebar arrangement

    /// The rows the sidebar draws, in the user's order, from the sections that can be listed. ⌘1 to ⌘9 index into this.
    func sidebarRows(_ available: [IronPetSection]) -> [IronPetSection] { layout.visible(available) }

    func setSectionHidden(_ section: IronPetSection, _ hidden: Bool) { layout.setHidden(section, hidden) }

    func moveRows(from offsets: IndexSet, to destination: Int, in available: [IronPetSection]) {
        layout.moveVisible(from: offsets, to: destination, in: available)
    }

    func moveRow(_ section: IronPetSection, before target: IronPetSection?, in available: [IronPetSection]) {
        layout.move(section, before: target, in: available)
    }

    /// The dashboards in the user's saved order. A new one goes last.
    func orderedDashboards(_ list: [RemoteDashboard]) -> [RemoteDashboard] {
        let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return layout.orderedDashboards(list.map(\.id)).compactMap { byID[$0] }
    }

    func forgetDashboards(_ removed: Set<String>) { layout.forgetDashboards(removed) }

    func moveDashboards(from offsets: IndexSet, to destination: Int, in ids: [String]) {
        layout.moveDashboards(from: offsets, to: destination, in: ids)
    }

    func moveDashboard(_ id: String, before target: String?, in ids: [String]) {
        layout.moveDashboard(id, before: target, in: ids)
    }

    /// Shows a user-defined dashboard.
    func open(dashboard id: String) {
        dashboardID = id
        section = .dashboard
    }

    /// The id of the sidebar row that is selected: a section's raw value, or `dashboard:<id>`.
    var selectedRowID: String {
        if section == .dashboard { return SidebarRow.dashboardRowID(dashboardID ?? "") }
        if section == .chat, listsPets { return SidebarRow.petRowID(chatAgentID) }
        return section.rawValue
    }

    /// A bubble was clicked: show the Notifications page with this entry open.
    func openNotification(_ id: String) {
        focusNotification = id
        section = .notifications
    }

    /// The width of the column as it is now: the rail's, or the sidebar's own.
    var columnWidth: CGFloat { sidebarCollapsed ? Self.railWidth : sidebarWidth }

    /// The drag ended with the edge at `width`: collapse to the rail below the snap width, otherwise expand to it.
    func endDrag(atWidth width: CGFloat) {
        if Self.showsRail(atWidth: width) {
            sidebarCollapsed = true
        } else {
            sidebarWidth = min(max(width, Self.minSidebarWidth), Self.maxSidebarWidth)
            sidebarCollapsed = false
        }
    }

    // MARK: Rail labels

    /// How long the pointer rests on a rail icon before its label shows.
    static var railTipDelay: Duration = .milliseconds(400)
    /// The label to draw beside a rail icon, or nil. A native `.help` tooltip does not show while ironpet is not the
    /// active app, which is the usual state of this floating window, so the rail draws its own label.
    @Published private(set) var railTip: RailTip?
    private var railTipTask: Task<Void, Never>?

    /// The pointer entered or left a rail icon. Entering shows the label after `railTipDelay`; leaving hides it.
    func hoverRail(_ tip: RailTip, hovering: Bool) {
        railTipTask?.cancel()
        guard hovering else {
            railTip = nil
            return
        }
        railTipTask = Task { [weak self] in
            try? await Task.sleep(for: Self.railTipDelay)
            guard !Task.isCancelled else { return }
            self?.railTip = tip
        }
    }

    /// Hides the label and cancels one that is still waiting: a click, or the sidebar changing state.
    func clearRailTip() {
        railTipTask?.cancel()
        railTip = nil
    }
}

/// Reorders the rail while an icon is dragged over another: the dragged icon takes the place of the one under it.
private struct RailDrop: DropDelegate {
    let target: IronPetSection
    let model: IronPetWindowModel
    let available: [IronPetSection]
    @Binding var dragged: IronPetSection?

    func dropEntered(info: DropInfo) {
        guard let dragged, dragged != target else { return }
        let rows = model.sidebarRows(available)
        guard let from = rows.firstIndex(of: dragged), let to = rows.firstIndex(of: target) else { return }
        // Dragging down puts it after the target, dragging up before it.
        let before = from < to ? rows.indices.contains(to + 1) ? rows[to + 1] : nil : target
        model.moveRow(dragged, before: before, in: available)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}

/// Reorders dashboard icons in the rail while one is dragged over another.
private struct DashboardRailDrop: DropDelegate {
    let target: String
    let model: IronPetWindowModel
    let ids: [String]
    @Binding var dragged: String?

    func dropEntered(info: DropInfo) {
        guard let dragged, dragged != target else { return }
        let rows = model.layout.orderedDashboards(ids)
        guard let from = rows.firstIndex(of: dragged), let to = rows.firstIndex(of: target) else { return }
        let before = from < to ? rows.indices.contains(to + 1) ? rows[to + 1] : nil : target
        model.moveDashboard(dragged, before: before, in: ids)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}

/// One row of the sidebar or one icon of the rail. Built-in sections and user-defined dashboards share this list, each with a stable
/// `id` (`inbox`, `dashboard:work`). The user's order and hiding apply to the built-in sections only. The dashboards follow them.
struct SidebarRow: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let section: IronPetSection
    var dashboardID: String?
    /// The icon's colour. Nil draws it in the sidebar's own style.
    var tint: String?
    var count = 0
    /// The agent of a pet row. Nil for every other row.
    var agentID: String?
    /// The sprite a pet row draws its face from. Nil draws agent 1's.
    var avatar: AvatarSprite?
    var petState = PetRowState.none

    static func dashboardRowID(_ id: String) -> String { "dashboard:\(id)" }
    static func petRowID(_ agentID: String) -> String { "chat:\(agentID)" }

    /// A pet's row, in place of Chat. `selected` is true while that pet's chat is the page on screen.
    static func pet(_ pet: WindowPet, name: String, selected: Bool) -> SidebarRow {
        SidebarRow(id: petRowID(pet.agentID), title: name, symbol: IronPetSection.chat.symbol, section: .chat, agentID: pet.agentID,
                   avatar: pet.avatar, petState: PetRowState(mood: pet.mood, selectedAndVisible: selected))
    }

    /// The label of this row's rail icon and the shortcut it shows. A pet's is its name and Chat's shortcut.
    func railLabel(in sections: [IronPetSection], modifiers: KeyCombo.Modifiers?) -> (name: String, shortcut: String?) {
        (title, section == .dashboard ? nil : section.shortcutLabel(in: sections, modifiers: modifiers))
    }

    /// The tooltip of the expanded row.
    func hint(in sections: [IronPetSection], modifiers: KeyCombo.Modifiers?) -> String {
        guard section != .dashboard else { return title }
        guard let shortcut = section.shortcutLabel(in: sections, modifiers: modifiers) else { return title }
        return "\(title) (\(shortcut))"
    }

    static func section(_ section: IronPetSection, count: Int = 0) -> SidebarRow {
        SidebarRow(id: section.rawValue, title: section.title, symbol: section.symbol, section: section, count: count)
    }

    static func dashboard(_ d: RemoteDashboard) -> SidebarRow {
        SidebarRow(id: dashboardRowID(d.id), title: d.title, symbol: d.icon, section: .dashboard, dashboardID: d.id, tint: d.color, count: d.count ?? 0)
    }

    /// The rows to list: `sections` in their order, then the dashboards in theirs. With two or more `pets`, a row for each of them
    /// stands where Chat is. `selectedPet` is the pet whose chat is on screen. `petName` is the name a pet without one shows.
    static func rows(sections: [IronPetSection], dashboards: [RemoteDashboard], pets: [WindowPet] = [], selectedPet: String? = nil,
                     petName: String = IronPetSection.chat.title, count: (IronPetSection) -> Int) -> [SidebarRow] {
        let built = sections.flatMap { section -> [SidebarRow] in
            guard section == .chat, pets.count > 1 else { return [.section(section, count: count(section))] }
            return pets.map { .pet($0, name: $0.name ?? petName, selected: $0.agentID == selectedPet) }
        }
        return built + dashboards.map(SidebarRow.dashboard)
    }

    /// The move of sections a move of rows means, for `rows` (the built-in rows, in order). Offsets over pet rows count as one move of
    /// Chat, and a drop between two pet rows lands before the group. Nil when the move changes nothing.
    static func sectionMove(rows: [SidebarRow], offsets: IndexSet, destination: Int) -> (offsets: IndexSet, destination: Int)? {
        var sectionIndex: [Int] = []
        var count = 0
        for (index, row) in rows.enumerated() {
            if index > 0, rows[index - 1].section == row.section { sectionIndex.append(count - 1) } else {
                sectionIndex.append(count)
                count += 1
            }
        }
        let moved = IndexSet(offsets.compactMap { sectionIndex.indices.contains($0) ? sectionIndex[$0] : nil })
        guard !moved.isEmpty else { return nil }
        let target = destination >= rows.count ? count : sectionIndex[max(0, destination)]
        return (moved, target)
    }
}

/// The text of a rail label and where its icon is, in the window's coordinates.
struct RailTip: Equatable {
    let name: String
    let shortcut: String?
    let frame: CGRect
}

struct IronPetWindowView: View {
    @ObservedObject private var shortcutSettings = SettingsAPI.live
    /// The open action picker; nil while it is closed.
    @State private var picker: ActionPickerModel?
    @ObservedObject var model: IronPetWindowModel
    @ObservedObject var agents: AgentsAPI
    @ObservedObject var alerts: AlertsAPI
    @ObservedObject var tasks: TasksAPI
    /// The user-defined dashboards. The placeholder in previews and tests that have none.
    @ObservedObject var dashboards: DashboardsAPI = .unavailable
    /// The Notifications page. Left at `empty` in tests and previews that do not show it; its row is hidden then.
    @ObservedObject var notifications = NotificationsModel.empty
    /// Nil in previews and tests that do not show it; its row is hidden then. With pets listed in the model, the selected pet's chat
    /// is drawn instead.
    var chat: ChatViewModel?
    var meetings: MeetingsAPI?
    /// Nil in previews, which cannot build the Automations section; its row is hidden then.
    var settings: SettingsModel?
    /// The Timeline page's content. Nil in tests that do not show it; its row is hidden then.
    var journal: JournalTimelineModel?
    /// The Time section's content. Nil in tests that do not show it; its row is hidden then.
    var review: ReviewAPI?
    /// The live Needs you list in the Inbox. Nil in tests and previews that do not show it.
    var needsYou: NeedsYouAPI?
    let actions: SessionActions
    @ObservedObject private var config = SettingsAPI.live
    @ObservedObject private var memoryModel = MemorySectionModel.shared

    /// Lets the Inbox open a memory page and a memory page open an inbox item.
    private func connectMemoryAndInbox() {
        MemoryLinkRouter.open = { [model, memoryModel] page in
            model.section = .memory
            memoryModel.showList()
            memoryModel.open(page)
        }
        memoryModel.inboxItems = { [tasks] page in tasks.items(mentioning: page) }
        memoryModel.openInboxItem = { [model] id in
            model.focusInboxItem = id
            model.section = .inbox
        }
    }

    /// A source chip under a fact: open the chat, meeting or capture it came from.
    private func openMemorySource(_ source: MemorySource) {
        switch source.kind {
        case .meeting:
            if let folder = source.target { model.focusMeeting = folder }
            model.section = .transcripts
        case .task: break
        case .screen: model.section = .screen
        case .automation: model.section = .automations
        case .chat: model.section = .chat
        case .user, .other: break
        }
    }

    var body: some View {
        // One background under the sidebar and the page; the sidebar is glass over it.
        ZStack {
            ChatBackdrop()
            HStack(spacing: 0) {
                sidebarColumn
                // The edge is a drag handle, wider than the line it sits on.
                Divider().overlay {
                    SidebarResizeHandle(
                        onBegin: { dragStart = liveWidth ?? model.columnWidth; model.clearRailTip() },
                        onDrag: { delta in
                            guard let start = dragStart else { return }
                            liveWidth = IronPetWindowModel.dragWidth(start: start, delta: delta)
                        },
                        onEnd: {
                            if let width = liveWidth { model.endDrag(atWidth: width) }
                            liveWidth = nil
                            dragStart = nil
                        })
                    .frame(width: 9)
                }
                .zIndex(1) // above the detail view, so the handle's wider hit area is not covered
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .coordinateSpace(name: RailHover.space)
        // Over the page, outside the rail, which clips its own content.
        .overlay(alignment: .topLeading) {
            if collapsed, let tip = model.railTip {
                RailLabel(tip: tip)
                    .offset(x: IronPetWindowModel.railWidth - 2, y: tip.frame.minY)
                    .frame(height: tip.frame.height, alignment: .leading)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: model.railTip)
        .overlay {
            if let picker {
                ActionPickerView(model: picker)
                    .transition(.opacity)
            }
        }
        .onChange(of: model.actionPickerOpen) { _, open in
            if open {
                picker = ActionPickerModel(commands: pickerCommands(), dismiss: { model.actionPickerOpen = false })
            } else {
                picker = nil
            }
        }
        // The pages the user followed in Memory are forgotten when they leave the section.
        .onChange(of: model.section) { _, section in if section != .memory { memoryModel.showList() } }
        .onAppear { connectMemoryAndInbox() }
        // A dashboard deleted while it is open leaves the user on the Chat page, not on an empty one.
        .onChange(of: dashboards.list().map(\.id)) { old, ids in
            // A deleted dashboard, from here, the page menu or an MCP call, leaves the saved order.
            model.forgetDashboards(Set(old).subtracting(ids))
            if model.section == .dashboard, let open = model.dashboardID, !ids.contains(open) { model.section = .chat }
        }
        .confirmationDialog("Delete \(deleting?.title ?? "dashboard")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { row in
            Button("Delete dashboard", role: .destructive) { if let id = row.dashboardID { try? dashboards.delete(id, agent: nil) } }
        } message: { _ in
            Text("Its icon and its saved data are removed. Automations that post to it stop working.")
        }
        .environment(\.textScale, CGFloat(config.config.window.resolvedTextSize.scale))
    }

    /// Every sidebar row in order: the built-in sections, then the dashboards.
    private var rows: [SidebarRow] {
        SidebarRow.rows(sections: shown, dashboards: model.orderedDashboards(dashboards.list()), pets: model.pets,
                        selectedPet: model.section == .chat ? model.chatAgentID : nil, petName: config.config.pet.name, count: count)
    }

    private func select(_ row: SidebarRow) {
        if let id = row.dashboardID {
            model.open(dashboard: id)
        } else if let agent = row.agentID {
            model.clearRailTip()
            actions.onSelectPet(agent)
            model.open(pet: agent)
        } else {
            model.section = row.section
        }
    }

    /// The sections that can be listed, whether or not the user hid them.
    private var available: [IronPetSection] {
        IronPetSection.shown(chat: chat != nil || !model.pets.isEmpty, transcripts: meetings != nil, automations: settings != nil,
                             notifications: notifications !== NotificationsModel.empty,
                             agents: model.agentsTracked, time: model.timeShown && review != nil, timeline: journal != nil)
    }

    /// The rows drawn, in the user's order without the hidden sections.
    private var shown: [IronPetSection] { model.sidebarRows(available) }

    /// The picker's actions for the rows and features of this moment.
    private func pickerCommands() -> [PickerCommand] {
        ActionPickerCommands.make(rows: rows, config: shortcutSettings.config, window: model, app: model.pickerActions,
                                  chatOpen: chat != nil, find: { model.section = .chat; model.findInChat() },
                                  textSize: { change in
                                      switch change {
                                      case "bigger": TextSizeMenu.increase()
                                      case "smaller": TextSizeMenu.decrease()
                                      default: TextSizeMenu.reset()
                                      }
                                  })
    }

    /// The modifiers of the "Go to sidebar row" shortcut, for the tooltips.
    private var sidebarModifiers: KeyCombo.Modifiers? { KeyboardShortcuts.sidebarModifiers(in: shortcutSettings.config) }

    /// Right-click on the sidebar: every section with a check, in the order of the sidebar.
    @ViewBuilder private var sectionMenu: some View {
        ForEach(model.layout.arranged(available)) { section in
            Toggle(section.title, isOn: Binding(
                get: { !model.layout.isHidden(section) },
                set: { model.setSectionHidden(section, !$0) }))
                .disabled(section == SidebarLayout.pinned)
        }
    }

    private var collapsed: Bool { model.sidebarCollapsed }
    /// The column's width while its edge is being dragged; nil otherwise.
    @State private var liveWidth: CGFloat?
    @State private var dragStart: CGFloat?
    /// Whether the column shows the rail: while dragging, whichever side of the snap width the edge is on.
    private var showsRail: Bool { liveWidth.map(IronPetWindowModel.showsRail(atWidth:)) ?? collapsed }

    /// While dragging, the rows never render narrower than their minimum; the rail shows below the snap width.
    private var columnWidth: CGFloat {
        guard let live = liveWidth else { return model.columnWidth }
        return showsRail ? live : max(live, IronPetWindowModel.minSidebarWidth)
    }

    /// The full sidebar or the icon rail, one glass column whose width animates between the two.
    private var sidebarColumn: some View {
        ZStack {
            if showsRail { rail.transition(.opacity) } else { sidebar.transition(.opacity) }
        }
        .frame(width: columnWidth)
        .clipped()
        // The whole column, insets included, is glass over the window background: a half-strength material, so the pattern stays visible through it.
        .background { Rectangle().fill(.ultraThinMaterial).opacity(IronPetGlass.strength) }
        .animation(.easeInOut(duration: 0.2), value: showsRail)
        .animation(.easeInOut(duration: 0.2), value: model.sidebarWidth)
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.selectedRowID }, set: { id in if let row = rows.first(where: { $0.id == id }) { select(row) } })) {
            // Only the built-in rows move. The dashboards follow them in the order the store lists them.
            ForEach(rows.filter { $0.dashboardID == nil }) { row($0) }
                .onMove { offsets, destination in
                    let builtIn = rows.filter { $0.dashboardID == nil }
                    guard let move = SidebarRow.sectionMove(rows: builtIn, offsets: offsets, destination: destination) else { return }
                    model.moveRows(from: move.offsets, to: move.destination, in: available)
                }
            ForEach(rows.filter { $0.dashboardID != nil }) { row($0) }
                .onMove { model.moveDashboards(from: $0, to: $1, in: dashboards.list().map(\.id)) }
        }
        .contextMenu { sectionMenu }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .top, spacing: 0) {
            // Room for the traffic lights, which the window draws over this strip.
            Color.clear.frame(height: PageHeaderMetrics.height)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action: actions.onSettings) {
                Label("Settings", systemImage: SharedSymbols.settings)
                    .labelStyle(.ironPetSidebar)
                    .scaledFont(13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .help(ShortcutKeys.label("app.settings").map { "Open ironpet Settings (\($0))" } ?? "Open ironpet Settings")
        }
    }

    /// Only the section icons, in the sidebar's order, under the traffic lights.
    private var rail: some View {
        VStack(spacing: 4) {
            ForEach(rows) { row in
                // A thin line sets the user's dashboards apart from the built-in sections.
                if row.dashboardID != nil, rows.first(where: { $0.dashboardID != nil })?.id == row.id {
                    Divider().frame(width: 28).padding(.vertical, 2)
                }
                let selected = model.selectedRowID == row.id
                let tint = row.tint.map(DashboardColors.color)
                // A tap gesture, not a Button: a Button takes the mouse-down, so `.onDrag` never starts on it.
                railIcon(row)
                    .frame(width: RailMarkMetrics.iconSize.width, height: RailMarkMetrics.iconSize.height)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 10).fill((tint ?? Color.accentColor).opacity(0.28))
                        }
                    }
                    .overlay(alignment: .topTrailing) { railBadge(row.count) }
                    .overlay(alignment: .topTrailing) { railMark(row.petState) }
                    .contentShape(Rectangle())
                    .onTapGesture { model.clearRailTip(); select(row) }
                    .foregroundStyle(tint ?? (selected ? Color.accentColor : Color.primary))
                    .railHover(model, name: row.railLabel(in: shown, modifiers: sidebarModifiers).name,
                               shortcut: row.railLabel(in: shown, modifiers: sidebarModifiers).shortcut)
                    .accessibilityLabel(row.title)
                    .accessibilityAddTraits(.isButton)
                    .blocksWindowDrag()
                    .contextMenu { dashboardMenu(row) }
                    .railReorder(row, model: model, available: available, dragged: $draggedRail,
                                 dashboardIDs: dashboards.list().map(\.id), draggedDashboard: $draggedDashboard)
            }
            Spacer(minLength: 0)
            Button(action: { model.clearRailTip(); actions.onSettings() }) {
                Image(systemName: SharedSymbols.settings).font(.system(size: 21)).frame(width: 40, height: 38).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .railHover(model, name: "Settings", shortcut: ShortcutKeys.label("app.settings"))
            .accessibilityLabel("Settings")
            .padding(.bottom, 10)
        }
        .padding(.top, PageHeaderMetrics.height + 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .contextMenu { sectionMenu }
    }

    @State private var draggedRail: IronPetSection?
    @State private var draggedDashboard: String?
    /// The dashboard whose delete the user is asked to confirm, from its sidebar menu.
    @State private var deleting: SidebarRow?

    @ViewBuilder private func railBadge(_ count: Int) -> some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 14, minHeight: 14)
                .background(Capsule().fill(Color.accentColor))
                .offset(x: 2, y: -2)
        }
    }

    /// A rail icon: the section's symbol, or a pet's face.
    @ViewBuilder private func railIcon(_ row: SidebarRow) -> some View {
        if row.agentID != nil {
            PetAvatar(size: 21).environment(\.petAvatar, row.avatar)
        } else {
            Image(systemName: row.symbol).font(.system(size: 21))
        }
    }

    /// A pet's mark in the rail: a spinner while it works, the attention dot when it needs you. Both sit where `RailMarkMetrics` says.
    @ViewBuilder private func railMark(_ state: PetRowState) -> some View {
        let size = RailMarkMetrics.markSize
        let offset = RailMarkMetrics.offset
        switch RailMark(for: state) {
        case .none: EmptyView()
        case .spinner:
            RailSpinner().frame(width: size, height: size).offset(x: offset.width, y: offset.height).accessibilityLabel("Working")
        case .dot:
            Circle().fill(Color.accentColor).frame(width: size, height: size).offset(x: offset.width, y: offset.height)
                .accessibilityLabel("Needs you")
        }
    }

    /// The working dots or the attention dot of a pet's row in the sidebar with names.
    @ViewBuilder private func petDot(_ state: PetRowState, size: CGFloat) -> some View {
        switch state {
        case .none: EmptyView()
        case .working:
            PulsingDots().frame(width: 24, height: 8).accessibilityLabel("Working")
        case .attention:
            Circle().fill(Color.accentColor).frame(width: size, height: size).accessibilityLabel("Needs you")
        }
    }

    private func row(_ row: SidebarRow) -> some View {
        Label {
            HStack(spacing: 6) {
                Text(row.title)
                if row.agentID != nil {
                    Spacer(minLength: 0)
                    petDot(row.petState, size: 7)
                }
            }
        } icon: {
            if row.agentID != nil {
                PetAvatar(size: 16).environment(\.petAvatar, row.avatar)
            } else {
                Image(systemName: row.symbol).foregroundStyle(row.tint.map(DashboardColors.color) ?? Color.primary)
            }
        }
        .labelStyle(.ironPetSidebar)
        .scaledFont(13)
        .badge(row.count)
        .tag(row.id)
        .help(row.hint(in: shown, modifiers: sidebarModifiers))
        .contextMenu { dashboardMenu(row) }
    }

    /// A dashboard's row offers Edit dashboard, which opens the dashboard's page and its popup.
    @ViewBuilder private func dashboardMenu(_ row: SidebarRow) -> some View {
        if let id = row.dashboardID {
            Button { model.clearRailTip(); model.open(dashboard: id); model.editingDashboard = id } label: { Label("Edit dashboard…", systemImage: "pencil") }
            Button("Delete dashboard…", role: .destructive) { model.clearRailTip(); deleting = row }
        }
    }

    private func count(_ section: IronPetSection) -> Int {
        switch section {
        case .agents: return agents.sessions.count
        case .alerts: return alerts.alerts.count
        case .notifications: return notifications.unread
        case .inbox: return tasks.suggestions.count
        default: return 0
        }
    }

    @ViewBuilder private var detail: some View {
        if model.section == .chat, let chat = model.selectedChat(fallback: chat) {
            // The chat draws its own floating header up to the top edge. One view for each pet, so a switch keeps neither's
            // find bar, selection nor scroll state.
            ChatView(session: chat).id(model.chatAgentID)
        } else {
            VStack(spacing: 0) {
                switch model.section {
                case .chat: EmptyView()
                case .agents: AgentsSection(agents: agents)
                case .alerts: AlertsSection(alerts: alerts, onAsk: actions.onAsk)
                case .notifications:
                    NotificationsSection(model: notifications, focus: $model.focusNotification)
                case .inbox:
                    InboxView(tasks: tasks, review: review, needsYou: needsYou, focus: $model.focusInboxItem, closeCount: model.closeCount, onOpenMeeting: { folder in
                        model.focusMeeting = folder
                        model.section = .transcripts
                    }, onOpenChat: actions.onOpenThread)
                case .transcripts:
                    if let meetings {
                        TranscriptsView(meetings: meetings, focus: $model.focusMeeting)
                    }
                case .screen:
                    if let screen = settings?.capture {
                        ScreenSection(model: screen.status, screen: screen, onOpenSettings: actions.onScreenSettings,
                                      onAppear: { screen.refreshStatus() })
                    } else {
                        ScreenSection(model: CaptureStatusModel(), onOpenSettings: actions.onScreenSettings)
                    }
                case .actions: ActionsSection(onTrick: actions.onTrick)
                case .automations:
                    if let settings {
                        AutomationsSettings(model: settings).frame(maxHeight: .infinity)
                    }
                case .memory:
                    MemorySection(model: memoryModel, onOpenSource: openMemorySource, onOpenSettings: actions.onMemorySettings)
                case .timeline:
                    if let journal {
                        TimelineSection(model: journal, onSummarise: actions.onJournalSummary)
                    }
                case .time:
                    if let review {
                        TimeSection(review: review, onOpenSettings: actions.onScreenSettings, initialPage: model.timePage, initialReview: model.timeReview)
                    }
                case .dashboard:
                    if let id = model.dashboardID {
                        DashboardPage(id: id, dashboards: dashboards, onOpenChat: { model.section = .chat }, editing: $model.editingDashboard)
                            .id(id)
                    }
                }
            }
            // A photo behind unfilled rows would hide their text; the built-in patterns are faint enough without it.
            .background { if config.config.chat.background == ChatBackground.customID { Rectangle().fill(.thinMaterial) } }
        }
    }
}

/// What the rows and buttons in the window's sections do.
struct SessionActions {
    var onAsk: (String) -> Void
    var onTrick: (PetController.Trick) -> Void
    var onTellGhost: (String) -> Void
    var onOpenThread: (String) -> Void
    var onOpenSession: (String) -> Void
    var onSettings: () -> Void = {}
    /// A pet's row was picked in the sidebar. The app makes that pet's agent the active one, as a click on the pet does.
    var onSelectPet: (String) -> Void = { _ in }
    /// Opens Settings on the Screen tab.
    var onScreenSettings: () -> Void = {}
    /// Opens Settings on the Memory tab.
    var onMemorySettings: () -> Void = {}
    /// "Summarise" on the Timeline: the text goes to the chat.
    var onJournalSummary: (String) -> Void = { _ in }
    static let none = SessionActions(onAsk: { _ in }, onTrick: { _ in }, onTellGhost: { _ in },
                                     onOpenThread: { _ in }, onOpenSession: { _ in })
}

/// Size of every section header and where its title sits. 52 pt is the height of a macOS unified toolbar (it was 30).
/// The window moves the traffic lights down to the middle of this band (`IronPetPanel.centerWindowButtons`), so the
/// title and the traffic lights share one center line.
enum PageHeaderMetrics {
    static let height: CGFloat = 52
}

/// The title of a section, with the actions that apply to all of it on the right. Every section, and the chat, uses it,
/// so the height and the title's position are the same everywhere. `leading` goes just before the title (the chat's avatar).
struct PageHeader<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            leading()
            Text(title)
                .scaledFont(15, weight: .semibold)
                .lineLimit(1)
                .background(FrameReader(role: .title))
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 16)
        .frame(height: PageHeaderMetrics.height)
        .background(FrameReader(role: .header))
    }
}

/// Reports where a header and its title were laid out, in window coordinates, so a test can compare sections.
struct PageHeaderFrames: PreferenceKey, Equatable {
    var header: CGRect?
    var title: CGRect?
    static let defaultValue = PageHeaderFrames()
    static func reduce(value: inout PageHeaderFrames, nextValue: () -> PageHeaderFrames) {
        let next = nextValue()
        value.header = value.header ?? next.header
        value.title = value.title ?? next.title
    }
}

struct FrameReader: View {
    enum Role { case header, title }
    let role: Role

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear.preference(key: PageHeaderFrames.self,
                                   value: role == .header ? PageHeaderFrames(header: frame) : PageHeaderFrames(title: frame))
        }
    }
}

extension PageHeader where Leading == EmptyView {
    init(title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(title: title, leading: { EmptyView() }, trailing: trailing)
    }
}

extension View {
    /// Puts a glass panel at the top of a section, the width of the section, with the window background showing
    /// through it. The section scrolls under the panel. The panel starts at the top of the window, under the
    /// transparent title bar, and is `PageHeaderMetrics.height` tall.
    func pageHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            GlassPanel { PageHeader(title: title, trailing: trailing) }
        }
    }

    /// The same panel with a view before the title, such as a back chevron.
    func pageHeader<Leading: View, Trailing: View>(_ title: String, @ViewBuilder leading: @escaping () -> Leading,
                                                   @ViewBuilder trailing: @escaping () -> Trailing) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            GlassPanel { PageHeader(title: title, leading: leading, trailing: trailing) }
        }
    }
}

/// How much of the material the sidebar and the headers use: half, so the pattern behind the window shows through the
/// glass instead of blurring away.
enum IronPetGlass {
    static let strength = SharedTheme.chromeStrength
}

/// The glass strip used by every section's header and by the chat header: a material with a hairline below it.
struct GlassPanel<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity)
            .background { Rectangle().fill(.ultraThinMaterial).opacity(IronPetGlass.strength) }
            .overlay(alignment: .bottom) {
                // An explicit line: a Divider takes its direction from the container it lands in and turned vertical in the chat's bar.
                Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            }
    }
}

/// Reports a rail icon's hover and position to the model, which shows the label.
private struct RailHover: ViewModifier {
    static let space = "ironpetWindow"
    let model: IronPetWindowModel
    let name: String
    let shortcut: String?
    @State private var frame = CGRect.zero

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { frame = proxy.frame(in: .named(Self.space)) }
                        .onChange(of: proxy.frame(in: .named(Self.space))) { _, new in frame = new }
                }
            }
            .onHover { hovering in
                model.hoverRail(RailTip(name: name, shortcut: shortcut, frame: frame), hovering: hovering)
            }
    }
}

private extension View {
    func railHover(_ model: IronPetWindowModel, name: String, shortcut: String?) -> some View {
        modifier(RailHover(model: model, name: name, shortcut: shortcut))
    }
}

/// The small rounded label beside a collapsed rail icon: the name, then its shortcut.
struct RailLabel: View {
    let tip: RailTip

    var body: some View {
        HStack(spacing: 8) {
            Text(tip.name).scaledFont(13, weight: .medium)
            if let shortcut = tip.shortcut {
                Text(shortcut).scaledFont(12).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
    }
}

/// The sidebar's draggable edge. An AppKit view, not a SwiftUI gesture: the window moves when dragged by its background,
/// and this view says a press on it must not.
struct SidebarResizeHandle: NSViewRepresentable {
    var onBegin: () -> Void
    var onDrag: (CGFloat) -> Void
    var onEnd: () -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }

    func updateNSView(_ view: HandleView, context: Context) {
        view.onBegin = onBegin
        view.onDrag = onDrag
        view.onEnd = onEnd
    }

    final class HandleView: NSView {
        var onBegin: () -> Void = {}
        var onDrag: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}
        private var startX: CGFloat = 0

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
        }

        override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func mouseDown(with event: NSEvent) {
            startX = event.locationInWindow.x
            onBegin()
        }

        override func mouseDragged(with event: NSEvent) { onDrag(event.locationInWindow.x - startX) }
        override func mouseUp(with event: NSEvent) { onEnd() }
    }
}

private extension View {
    /// Dragging reorders the built-in rows among themselves and the dashboards among themselves. The two never mix.
    @ViewBuilder func railReorder(_ row: SidebarRow, model: IronPetWindowModel, available: [IronPetSection], dragged: Binding<IronPetSection?>,
                                  dashboardIDs: [String], draggedDashboard: Binding<String?>) -> some View {
        if let id = row.dashboardID {
            onDrag {
                dragged.wrappedValue = nil
                draggedDashboard.wrappedValue = id
                return NSItemProvider(object: row.id as NSString)
            }
            .onDrop(of: [.text], delegate: DashboardRailDrop(target: id, model: model, ids: dashboardIDs, dragged: draggedDashboard))
        } else {
            onDrag {
                draggedDashboard.wrappedValue = nil
                dragged.wrappedValue = row.section
                return NSItemProvider(object: row.section.rawValue as NSString)
            }
            .onDrop(of: [.text], delegate: RailDrop(target: row.section, model: model, available: available, dragged: dragged))
        }
    }
}

/// The window moves when dragged by its background, which would take a press on a rail icon before `.onDrag` sees it.
/// While the pointer is over the icon, the window stops being movable by its background.
private struct BlocksWindowDrag: ViewModifier {
    @State private var window = WindowBox()

    func body(content: Content) -> some View {
        content
            .background(WindowReader(box: window))
            .onHover { hovering in window.window?.isMovableByWindowBackground = !hovering }
            .onDisappear { window.window?.isMovableByWindowBackground = true }
    }
}

private final class WindowBox { weak var window: NSWindow? }

private struct WindowReader: NSViewRepresentable {
    let box: WindowBox

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { box.window = view.window }
    }
}

private extension View {
    func blocksWindowDrag() -> some View { modifier(BlocksWindowDrag()) }
}
