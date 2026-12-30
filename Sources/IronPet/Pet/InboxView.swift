import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import IronPetKit
import SwiftUI

/// The Inbox section of the ironpet window, as a task list. An "Add a task" line opens a short form in place. Each open item has a round
/// checkbox that crosses it out where it stands, and a second tick reopens it. A click on a row opens its details in a panel beside the
/// list. Pointing at a row shows its Date and Remove buttons. Items resolved today are listed at the end with the reason.
struct InboxView: View {
    @ObservedObject var tasks: TasksAPI
    @StateObject private var state: InboxState
    /// Set where the weekly review exists: the items it filed get an "Automate this" button.
    var review: ReviewAPI?
    /// Set where the live Needs you list can read agents and pull requests. Nil hides it.
    var needsYou: NeedsYouAPI?
    let onOpenMeeting: (String) -> Void
    var onOpenChat: (String) -> Void = { _ in }
    /// Set when a memory page's Inbox list opened an item: the item's id. The view opens it and clears this.
    @Binding var focus: String?
    /// Changes each time the window closes. The visit ends then, as it does when the person opens another section.
    var closeCount = 0

    @State private var nav = ListNavigation<String>()
    @State private var search = ""
    @State private var resolvedOpen = true
    @State private var resolvedAll = false
    /// Only items with this label show. Nil shows all.
    @State private var labelFilter: String?
    /// How the open items are grouped. The Mac keeps its own choice under `InboxGroupingStore.macKey`.
    @State private var grouping: InboxGroupingMode
    /// Draws this item's row as if the pointer were over it. Only the previews set it.
    private let hovered: String?

    /// Where the choice is kept. `--render-previews` points this at a throwaway suite so it never writes the user's choice.
    nonisolated(unsafe) static var groupingDefaults = UserDefaults.standard
    private static var groupingStore: InboxGroupingStore { InboxGroupingStore(defaults: groupingDefaults, key: InboxGroupingStore.macKey) }

    /// The grouping the Inbox opens with: the saved choice, or By date when the person never picked one.
    static var savedGrouping: InboxGroupingMode { groupingStore.mode }

    /// What `--render-previews` shows in the next Inbox it draws, by item title. Nil in the app.
    struct Preview {
        var opened: String?
        var adding = false
        /// A title typed in the Add a task form, with Today chosen.
        var addTitle: String?
        var hovered: String?
        var ticked: [String] = []
    }

    nonisolated(unsafe) static var preview: Preview?

    /// The width of the details panel in a content area `total` wide: 250 pt, or less in a narrow window so the list keeps at least
    /// 280 pt. Its texts shorten when it is narrower than they are.
    static func panelWidth(in total: CGFloat) -> CGFloat { min(250, max(240, total - 280)) }

    enum Content: Equatable { case unavailable, empty, list }

    /// Items held in memory stay visible. With none, the unavailable state replaces "Nothing in the inbox", which would be wrong while the real list is out of reach.
    static func content(unavailable: Bool, isEmpty: Bool) -> Content { !isEmpty ? .list : unavailable ? .unavailable : .empty }

    /// Resolved rows shown before "Show more".
    static let resolvedPreview = 8

    /// The key an open item has in the navigation.
    static func openKey(_ item: TaskSuggestion) -> String { "open:" + item.id }

    /// The key an item id has in the navigation.
    static func openKey(id: String) -> String { "open:" + id }

    /// The key a resolved item has: a later item can reuse the id of a resolved one, so the time is part of it.
    static func resolvedKey(_ record: ResolvedSuggestion) -> String { "resolved:\(record.id):\(record.resolved.timeIntervalSince1970)" }

    init(tasks: TasksAPI, review: ReviewAPI? = nil, needsYou: NeedsYouAPI? = nil, focus: Binding<String?> = .constant(nil), closeCount: Int = 0,
         onOpenMeeting: @escaping (String) -> Void, onOpenChat: @escaping (String) -> Void = { _ in }, grouping: InboxGroupingMode? = nil,
         opened: String? = nil) {
        self._grouping = State(initialValue: grouping ?? Self.savedGrouping)
        let preview = Self.preview
        let state = InboxState(tasks: tasks, adding: preview?.adding ?? false)
        if let title = preview?.addTitle, var quick = state.adding {
            quick.form.title = title
            quick.choose(.today)
            state.adding = quick
        }
        func id(_ title: String?) -> String? { title.flatMap { title in tasks.suggestions.first { $0.title == title }?.id } }
        for title in preview?.ticked ?? [] { if let item = tasks.suggestions.first(where: { $0.title == title }) { state.toggle(item) } }
        self._state = StateObject(wrappedValue: state)
        self.hovered = id(preview?.hovered)
        self._nav = State(initialValue: ListNavigation(opened: opened ?? id(preview?.opened).map { Self.openKey(id: $0) }))
        self.tasks = tasks
        self.review = review
        self.needsYou = needsYou
        self._focus = focus
        self.closeCount = closeCount
        self.onOpenMeeting = onOpenMeeting
        self.onOpenChat = onOpenChat
    }

    /// Opens the item a memory page's Inbox list named, when it is still open.
    private func openFocused() {
        guard let id = focus else { return }
        focus = nil
        if let item = tasks.suggestions.first(where: { $0.id == id }) { nav.open(Self.openKey(item)) }
    }

    var body: some View {
        GeometryReader { geometry in
            let panelWidth = Self.panelWidth(in: geometry.size.width)
            HStack(spacing: 0) {
                ListScreen(title: IronPetSection.inbox.title, search: $search, titleView: AnyView(header), compact: nav.opened != nil, trailing: { toolbar }) {
                    listPage
                }
                if let key = nav.opened {
                    Divider()
                    detailsPanel(key)
                        .frame(width: panelWidth)
                        .frame(maxHeight: .infinity)
                        .background(Color.primary.opacity(0.03))
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .onAppear { openFocused() }
        .onDisappear { state.end() }
        .onChange(of: focus) { _, _ in openFocused() }
        .onChange(of: closeCount) { _, _ in state.end() }
        .onExitCommand { if state.escape(panelOpen: nav.opened != nil) == .closedPanel { nav.close() } }
    }

    // MARK: Header

    private var toolbar: some View {
        let labels = TaskSuggestion.labelsInUse(tasks.suggestions)
        return Group {
            if !labels.isEmpty || labelFilter != nil {
                Menu {
                    Button("All labels") { labelFilter = nil }
                    Divider()
                    ForEach(labels, id: \.self) { label in
                        Button { labelFilter = label } label: {
                            if let current = labelFilter, InboxLabels.contains([current], label) {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    if nav.opened != nil, labelFilter == nil {
                        Image(systemName: "tag")
                    } else {
                        Label(labelFilter ?? "Labels", systemImage: "tag")
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .scaledFont(13)
                .help("Show only the tasks with one label")
                .accessibilityLabel("Filter by label")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(IronPetSection.inbox.title).scaledFont(15, weight: .semibold)
            if state.openCount > 0 {
                Text("\(state.openCount) open").scaledFont(13).foregroundStyle(.secondary)
            }
            groupingMenu
        }
        .lineLimit(1)
        .fixedSize()
    }

    /// The By source, By date and No grouping choice. It saves the pick, so the Inbox opens the same way after a restart.
    private var groupingMenu: some View {
        Menu {
            Picker("Group", selection: Binding(get: { grouping }, set: { grouping = $0; Self.groupingStore.mode = $0 })) {
                ForEach(InboxGroupingMode.allCases, id: \.self) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            if nav.opened != nil {
                Image(systemName: grouping.symbol)
            } else {
                Label(grouping.title, systemImage: grouping.symbol)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .scaledFont(13)
        .help("Group the items by source or by date, or show one list")
        .accessibilityLabel("Group the Inbox")
        .accessibilityValue(grouping.title)
    }

    // MARK: Details panel

    @ViewBuilder private func detailsPanel(_ key: String) -> some View {
        if let id = key.hasPrefix("open:") ? String(key.dropFirst(5)) : nil, let item = state.item(id) {
            InboxDetailsPanel(
                item: item, ticked: state.isTicked(id), mode: grouping, state: state, tasks: tasks, review: review,
                onClose: { nav.close() },
                onToggle: { let newID = state.toggle(item); if newID != id { nav.open(Self.openKey(id: newID)) } },
                onRemove: { state.remove(item); nav.close() },
                onOpenURL: open(_:), onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
                .id(id)
        } else if let record = tasks.resolvedToday().first(where: { Self.resolvedKey($0) == key }) {
            InboxResolvedPanel(record: record, onClose: { nav.close() }, onOpenURL: open(_:), onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
        } else {
            // The item was marked done or removed elsewhere while it was open.
            Color.clear.onAppear { nav.close() }
        }
    }

    // MARK: List

    private var listPage: some View {
        VStack(spacing: 0) {
            if let reason = tasks.unavailable {
                DatabaseBanner(reason: reason)
            }
            addLine
            if let needsYou {
                NeedsYouSection(api: needsYou, onOpenURL: open(_:))
            }
            let list = state.list(mode: grouping, label: labelFilter, search: search)
            let content = Self.content(unavailable: tasks.unavailable != nil, isEmpty: tasks.suggestions.isEmpty && resolved.isEmpty && list.groups.isEmpty)
            if content == .unavailable {
                Spacer()
            } else if content == .empty {
                EmptyState(symbol: SharedSymbols.tasks, title: "Nothing in the inbox",
                           detail: "Action items from your meetings, and things \(petName) finds for you, wait here.")
            } else if list.groups.isEmpty, shownResolved.isEmpty {
                NoMatches()
            } else {
                ListScroll {
                    ForEach(list.groups, id: \.kind) { group in
                        if grouping.showsHeadings {
                            InboxGroupHeader(symbol: group.symbol, title: group.title, count: list.count(of: group))
                        }
                        if group.added.isEmpty {
                            ForEach(group.items) { row($0) }
                        } else {
                            ForEach(group.added, id: \.title) { run in
                                InboxAddedHeader(title: run.title, count: run.items.filter { !list.tickedIDs.contains($0.id) }.count)
                                ForEach(run.items) { row($0) }
                            }
                        }
                    }
                    if !shownResolved.isEmpty { resolvedSection }
                }
            }
        }
    }

    /// The "Add a task" line, or the short form it opens into.
    @ViewBuilder private var addLine: some View {
        Group {
            if let quick = state.adding {
                InboxQuickAddView(quick: Binding(get: { quick }, set: { state.adding = $0 }), usedLabels: TaskSuggestion.labelsInUse(tasks.suggestions),
                                  error: state.error, onAdd: { state.submitAdding() }, onCancel: { state.cancelAdding() })
            } else {
                Button { state.startAdding() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus").scaledFont(14)
                        Text("Add a task").scaledFont(14)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.18)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add a task to the inbox")
                .accessibilityLabel("Add a task")
            }
        }
        .padding(.horizontal, ListScreenMetrics.gutter)
        .padding(.top, 12)
        .listColumn()
    }

    private func row(_ item: TaskSuggestion) -> some View {
        let ticked = state.isTicked(item.id)
        return InboxRow(model: InboxRowModel(item: item, ticked: ticked, mode: grouping), item: item,
                        selected: nav.opened == Self.openKey(item), state: state, forceHover: hovered == item.id,
                        onToggle: { let newID = state.toggle(item); if nav.opened == Self.openKey(item), newID != item.id { nav.open(Self.openKey(id: newID)) } },
                        onRemove: { state.remove(item); if nav.opened == Self.openKey(item) { nav.close() } },
                        onOpenURL: open(_:), onShow: { nav.open(Self.openKey(item)) }, onAutomate: ticked ? nil : automation(for: item))
    }

    @ViewBuilder private var resolvedSection: some View {
        Button { resolvedOpen.toggle() } label: {
            InboxGroupHeader(symbol: resolvedOpen ? "chevron.down" : "chevron.right", title: "Resolved today", count: shownResolved.count)
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .accessibilityLabel("Resolved today, \(shownResolved.count)")
        .accessibilityHint(resolvedOpen ? "Hides the resolved items" : "Shows the resolved items")
        if resolvedOpen {
            let visible = resolvedAll ? shownResolved : Array(shownResolved.prefix(Self.resolvedPreview))
            ForEach(visible, id: \.resolved) { record in
                InboxResolvedRow(record: record, onShow: { nav.open(Self.resolvedKey(record)) })
            }
            if shownResolved.count > visible.count {
                Button("Show \(shownResolved.count - visible.count) more") { resolvedAll = true }
                    .buttonStyle(.link).scaledFont(12.5).padding(.horizontal, 2)
            }
        }
    }

    /// The open items that pass the label filter and the search, grouped the way `mode` says. The filters run before the grouping, so
    /// changing the mode never brings back an item they hide.
    static func groups(_ items: [TaskSuggestion], label: String?, search: String, mode: InboxGroupingMode, now: Date = Date(),
                       calendar: Calendar = .current) -> [InboxGroup<TaskSuggestion>] {
        TaskSuggestion.groups(TaskSuggestion.filter(items, label: label).filter {
            ListSearch.matches(search, in: [$0.title, $0.notes] + $0.labels)
        }, mode: mode, now: now, calendar: calendar)
    }

    private var resolved: [ResolvedSuggestion] { state.resolvedToday }

    private var shownResolved: [ResolvedSuggestion] {
        resolved.filter { ListSearch.matches(search, in: [$0.title, $0.reason]) }
    }

    private var petName: String { SettingsAPI.live.config.pet.name }

    /// "Automate this" for an item the weekly review filed. The click opens a chat with the item and its evidence. The agent asks
    /// before it creates anything.
    private func automation(for item: TaskSuggestion) -> (() -> Void)? {
        guard let review, review.isReviewSuggestion(item) else { return nil }
        return { _ = review.automate(item.id) }
    }

    private func open(_ url: URL) { NSWorkspace.shared.open(url) }
}


// MARK: - Needs you

/// The live list above the inbox items: agents that wait for the user and pull requests that wait for a merge or a review. It is built
/// from live state while the Inbox is open and shows nothing when there is nothing, or when `hc` and `gh` are missing.
struct NeedsYouSection: View {
    @ObservedObject var api: NeedsYouAPI
    let onOpenURL: (URL) -> Void

    @State private var showAll = false

    /// Rows shown before "Show more".
    static let preview = 5

    var body: some View {
        let entries = api.entries
        Group {
            if !entries.isEmpty {
                let visible = showAll ? entries : Array(entries.prefix(Self.preview))
                VStack(alignment: .leading, spacing: 6) {
                    InboxGroupHeader(symbol: "bell.badge", title: "Needs you", count: entries.count)
                    ForEach(visible) { entry in
                        NeedsYouRow(entry: entry, onOpen: { open(entry) })
                    }
                    if entries.count > visible.count {
                        Button("Show \(entries.count - visible.count) more") { showAll = true }
                            .buttonStyle(.link).scaledFont(12.5).padding(.horizontal, 2)
                    }
                }
                .padding(.horizontal, ListScreenMetrics.gutter)
                .padding(.top, 12)
                .padding(.bottom, 2)
                .listColumn()
            }
        }
        .onAppear { api.start() }
        .onDisappear { api.stop() }
    }

    private func open(_ entry: NeedsYouEntry) {
        if let url = entry.url { onOpenURL(url) } else { api.focus(entry) }
    }
}

private struct NeedsYouRow: View {
    let entry: NeedsYouEntry
    let onOpen: () -> Void

    @State private var hovering = false

    private var symbol: String {
        switch entry.kind {
        case .terminal, .agentPrompt: return "terminal"
        case .pullRequestToMerge: return "arrow.triangle.merge"
        case .pullRequestToReview: return "eye"
        }
    }

    private var action: String {
        switch entry.kind {
        case .terminal, .agentPrompt: return "Focus"
        case .pullRequestToMerge, .pullRequestToReview: return "Open"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).scaledFont(13).foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
            Text(entry.title).scaledFont(13, weight: .medium).lineLimit(1)
            Text(entry.detail).scaledFont(12).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
            Spacer(minLength: 8)
            Button(action: onOpen) {
                HStack(spacing: 3) {
                    Text(action)
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help(entry.url == nil ? "Bring the terminal to the front" : "Open the pull request")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.09 : 0.05)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(entry.title), \(entry.detail)")
        .accessibilityAction(named: action, onOpen)
    }
}

// MARK: - Time

enum InboxTime {
    /// When an item arrived: "27 Nov, 15:04" in the user's language and clock.
    static func arrived(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).hour().minute()) }

    /// When an item was resolved today: "16:31".
    static func resolved(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
}

// MARK: - Rows

/// The small heading of a run inside No due date: "Yesterday 2". Quieter than a group heading.
private struct InboxAddedHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Text("\(count)").foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .scaledFont(11.5)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct InboxGroupHeader: View {
    let symbol: String
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).scaledFont(10.5).accessibilityHidden(true)
            Text(title.uppercased()).tracking(0.6)
            Text("\(count)").foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .scaledFont(11.5, weight: .semibold)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .contentShape(Rectangle())
    }
}


private struct InboxResolvedRow: View {
    let record: ResolvedSuggestion
    let onShow: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark").scaledFont(12, weight: .bold).foregroundStyle(.green).frame(width: 18)
                .accessibilityHidden(true)
            Text(record.title).scaledFont(13, weight: .medium).strikethrough().foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(record.reason).scaledFont(13).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(InboxTime.resolved(record.resolved)).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.09 : 0.05)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onShow)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(record.title), resolved by \(record.resolverLabel). \(record.reason)")
        .accessibilityAction(named: "Show details", onShow)
    }
}

/// The header card of a resolved item: who resolved it and when, the title, and where it came from.
struct InboxResolvedHeader: View {
    let record: ResolvedSuggestion
    let onOpenChat: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(record.statusLine(time: InboxTime.resolved(record.resolved)), systemImage: "checkmark.circle.fill")
                .scaledFont(13.5, weight: .semibold)
                .foregroundStyle(.green)
            Text(record.title).scaledFont(24, weight: .bold).textSelection(.enabled)
            InboxOriginText(line: record.originLine, time: InboxTime.arrived(record.created), onOpenChat: onOpenChat)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardMaterial()
    }
}

/// "Found by the inbox scan in a chat between the user and Bunny, 27 Nov, 15:04" with the word chat as a link that opens the thread.
struct InboxOriginText: View {
    let line: InboxOriginLine
    let time: String
    let onOpenChat: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: line.symbol).scaledFont(11).accessibilityHidden(true)
            Text(InboxChatLink.text(line, time: time))
                .scaledFont(13)
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    guard let thread = InboxChatLink.thread(from: url) else { return .discarded }
                    onOpenChat(thread)
                    return .handled
                })
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One row for each place the item came from: its name on the left and, on the right, the link that opens the chat, the meeting or the page.
struct InboxSourcesSection: View {
    let rows: [InboxSourceRow]
    let onOpenURL: (URL) -> Void
    let onOpenChat: (String) -> Void
    let onOpenMeeting: (String) -> Void

    var body: some View {
        if !rows.isEmpty {
            CardSection(title: "Sources") {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider() }
                    HStack(spacing: 8) {
                        Label { Text(row.title) } icon: { Image(systemName: row.symbol).frame(width: 16) }
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if let title = row.actionTitle {
                            Button(title) { perform(row.action) }
                                .buttonStyle(.link)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .scaledFont(13.5)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                }
            }
        }
    }

    private func perform(_ action: InboxSourceRow.Action) {
        switch action {
        case .showChat(let thread): onOpenChat(thread)
        case .openURL(let url): onOpenURL(url)
        case .openMeeting(let folder): onOpenMeeting(folder)
        case .none: break
        }
    }
}
