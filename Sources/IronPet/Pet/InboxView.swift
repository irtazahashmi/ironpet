import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import IronPetKit
import SwiftUI

/// The Inbox section of the ironpet window: action items from meetings, chats, the screen and the watchers and agents that found them,
/// in one group for each place they came from, newest first. A row is one line: the Done circle, the title, when it arrived and, when
/// the item has a link, an Open button. Clicking a row opens its page. Items resolved today are listed at the end with the reason.
struct InboxView: View {
    @ObservedObject var tasks: TasksAPI
    /// Set where the weekly review exists: the items it filed get an "Automate this" button.
    var review: ReviewAPI?
    /// Set where the live Needs you list can read agents and pull requests. Nil hides it.
    var needsYou: NeedsYouAPI?
    let onOpenMeeting: (String) -> Void
    var onOpenChat: (String) -> Void = { _ in }
    /// Set when a memory page's Inbox list opened an item: the item's id. The view opens it and clears this.
    @Binding var focus: String?

    @State private var nav = ListNavigation<String>()
    @State private var search = ""
    @State private var resolvedOpen = true
    @State private var resolvedAll = false
    /// The add or edit form, when it is open.
    @State private var editor: InboxEditor?
    /// Only items with this label show. Nil shows all.
    @State private var labelFilter: String?
    /// How the open items are grouped. The Mac keeps its own choice under `InboxGroupingStore.macKey`.
    @State private var grouping: InboxGroupingMode

    /// Where the choice is kept. `--render-previews` points this at a throwaway suite so it never writes the user's choice.
    nonisolated(unsafe) static var groupingDefaults = UserDefaults.standard
    private static var groupingStore: InboxGroupingStore { InboxGroupingStore(defaults: groupingDefaults, key: InboxGroupingStore.macKey) }

    enum Content: Equatable { case unavailable, empty, list }

    /// Items held in memory stay visible. With none, the unavailable state replaces "Nothing in the inbox", which would be wrong while the real list is out of reach.
    static func content(unavailable: Bool, isEmpty: Bool) -> Content { !isEmpty ? .list : unavailable ? .unavailable : .empty }

    /// Resolved rows shown before "Show more".
    static let resolvedPreview = 8

    /// The key an open item has in the navigation.
    static func openKey(_ item: TaskSuggestion) -> String { "open:" + item.id }

    /// The key a resolved item has: a later item can reuse the id of a resolved one, so the time is part of it.
    static func resolvedKey(_ record: ResolvedSuggestion) -> String { "resolved:\(record.id):\(record.resolved.timeIntervalSince1970)" }

    init(tasks: TasksAPI, review: ReviewAPI? = nil, needsYou: NeedsYouAPI? = nil, focus: Binding<String?> = .constant(nil), onOpenMeeting: @escaping (String) -> Void,
         onOpenChat: @escaping (String) -> Void = { _ in }, grouping: InboxGroupingMode? = nil) {
        self._grouping = State(initialValue: grouping ?? Self.groupingStore.mode)
        self.tasks = tasks
        self.review = review
        self.needsYou = needsYou
        self._focus = focus
        self.onOpenMeeting = onOpenMeeting
        self.onOpenChat = onOpenChat
    }

    /// Opens the item a memory page's Inbox list named, when it is still open.
    private func openFocused() {
        guard let id = focus else { return }
        focus = nil
        if let item = tasks.suggestions.first(where: { $0.id == id }) { editor = nil; nav.open(Self.openKey(item)) }
    }

    var body: some View {
        ListScreen(title: IronPetSection.inbox.title, search: $search, detailOpen: isDetailOpen,
                   titleView: isDetailOpen ? nil : AnyView(header), trailing: { toolbar }) {
            // The list stays in the hierarchy under the detail page so its scroll position survives opening an item.
            ZStack {
                listPage
                    .opacity(isDetailOpen ? 0 : 1)
                    .allowsHitTesting(!isDetailOpen)
                    .accessibilityHidden(isDetailOpen)
                if let editor {
                    editPage(editor)
                        .background(Color(nsColor: .windowBackgroundColor).opacity(0.001))
                        .transition(.opacity)
                } else if let key = nav.opened {
                    detailPage(key)
                        .background(Color(nsColor: .windowBackgroundColor).opacity(0.001))
                        .transition(.opacity)
                }
            }
        }
        .onAppear { openFocused() }
        .onChange(of: focus) { _, _ in openFocused() }
    }

    private var isDetailOpen: Bool { nav.opened != nil || editor != nil }

    // MARK: Add and edit

    private var toolbar: some View {
        HStack(spacing: 8) {
            let labels = TaskSuggestion.labelsInUse(tasks.suggestions)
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
                    Label(labelFilter ?? "Labels", systemImage: "tag")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .scaledFont(.caption)
                .help("Show only the tasks with one label")
                .accessibilityLabel("Filter by label")
            }
            Button { editor = .add } label: { Label("Add task", systemImage: "plus") }
                .controlSize(.small)
                .fixedSize()
                .help("Add a task to the inbox")
        }
    }

    @ViewBuilder private func editPage(_ editor: InboxEditor) -> some View {
        switch editor {
        case .add:
            InboxEditPage(editor: editor, form: InboxEditForm(), usedLabels: TaskSuggestion.labelsInUse(tasks.suggestions),
                          onSave: { form in
                              do {
                                  try tasks.add(title: form.title, notes: form.notes, due: form.due, labels: form.labels)
                                  self.editor = nil
                                  return nil
                              } catch { return error.localizedDescription }
                          }, onCancel: { self.editor = nil })
        case .edit(let id):
            if let item = tasks.suggestions.first(where: { $0.id == id }) {
                InboxEditPage(editor: editor, form: InboxEditForm(item: item), usedLabels: TaskSuggestion.labelsInUse(tasks.suggestions),
                              onSave: { form in
                                  do {
                                      // The user's own edit: the change log names no agent.
                                      try tasks.edit(EditSuggestionRequest(id: id, title: form.title, notes: form.notes, due: form.due, labels: form.labels), agent: nil)
                                      self.editor = nil
                                      return nil
                                  } catch { return error.localizedDescription }
                              }, onCancel: { self.editor = nil })
            } else {
                // The item was marked done or removed elsewhere while its form was open.
                Color.clear.onAppear { self.editor = nil }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(IronPetSection.inbox.title).scaledFont(15, weight: .semibold)
            if !tasks.suggestions.isEmpty {
                Text("\(tasks.suggestions.count) open").scaledFont(13).foregroundStyle(.secondary)
            }
            groupingMenu
        }
        .lineLimit(1)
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
            Label(grouping.title, systemImage: grouping.symbol)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .scaledFont(.caption)
        .help("Group the items by source or by date, or show one list")
        .accessibilityLabel("Group the Inbox")
        .accessibilityValue(grouping.title)
    }

    // MARK: Item page

    @ViewBuilder private func detailPage(_ key: String) -> some View {
        if let item = tasks.suggestions.first(where: { Self.openKey($0) == key }) {
            ListDetailPage(section: "Inbox", onBack: { nav.close() }) {
                InboxItemHeader(item: item, title: tasks.mentionIndex().segments(in: item.title), onDone: { done(item); nav.close() }, onRemove: { remove(item); nav.close() },
                                onEdit: { editor = .edit(item.id) },
                                onOpenURL: open(_:), onOpenChat: onOpenChat, onAutomate: automation(for: item))
                if !item.shownNotes.isEmpty {
                    CardSection(title: "Notes") {
                        MarkdownView(text: tasks.mentionIndex().markdown(item.shownNotes), size: 13).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                InboxSourcesSection(rows: item.sourceRows, onOpenURL: open(_:), onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
            }
        } else if let record = tasks.resolvedToday().first(where: { Self.resolvedKey($0) == key }) {
            ListDetailPage(section: "Inbox", onBack: { nav.close() }) {
                InboxResolvedHeader(record: record, onOpenChat: onOpenChat)
                CardSection(title: "Evidence") {
                    Text(record.reason).scaledFont(13).textSelection(.enabled).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
                InboxSourcesSection(rows: record.sourceRows, onOpenURL: open(_:), onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
            }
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
            if let needsYou {
                NeedsYouSection(api: needsYou, onOpenURL: open(_:))
            }
            let content = Self.content(unavailable: tasks.unavailable != nil, isEmpty: tasks.suggestions.isEmpty && resolved.isEmpty)
            if content == .unavailable {
                Spacer()
            } else if content == .empty {
                EmptyState(symbol: SharedSymbols.tasks, title: "Nothing in the inbox",
                           detail: "Action items from your meetings, and things \(petName) finds for you, wait here.")
            } else if groups.isEmpty, shownResolved.isEmpty {
                NoMatches()
            } else {
                ListScroll {
                    ForEach(groups, id: \.kind) { group in
                        if grouping.showsHeadings {
                            InboxGroupHeader(symbol: group.symbol, title: group.title, count: group.items.count)
                        }
                        if group.added.isEmpty {
                            ForEach(group.items) { row($0) }
                        } else {
                            ForEach(group.added, id: \.title) { run in
                                InboxAddedHeader(title: run.title, count: run.items.count)
                                ForEach(run.items) { row($0) }
                            }
                        }
                    }
                    if !shownResolved.isEmpty { resolvedSection }
                }
            }
        }
    }

    private func row(_ item: TaskSuggestion) -> some View {
        InboxRow(item: item, onDone: { done(item) }, onRemove: { remove(item) }, onOpenURL: open(_:),
                 onShow: { nav.open(Self.openKey(item)) }, onAutomate: automation(for: item), wideAction: wideActions)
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

    private var groups: [InboxGroup<TaskSuggestion>] {
        Self.groups(tasks.suggestions, label: labelFilter, search: search, mode: grouping)
    }

    /// The open items that pass the label filter and the search, grouped the way `mode` says. The filters run before the grouping, so
    /// changing the mode never brings back an item they hide.
    static func groups(_ items: [TaskSuggestion], label: String?, search: String, mode: InboxGroupingMode, now: Date = Date(),
                       calendar: Calendar = .current) -> [InboxGroup<TaskSuggestion>] {
        TaskSuggestion.groups(TaskSuggestion.filter(items, label: label).filter {
            ListSearch.matches(search, in: [$0.title, $0.notes] + $0.labels)
        }, mode: mode, now: now, calendar: calendar)
    }

    private var resolved: [ResolvedSuggestion] { tasks.resolvedToday() }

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

    private var wideActions: Bool { review.map { api in tasks.suggestions.contains(where: api.isReviewSuggestion) } ?? false }

    // The user's own Done and Remove: the change log names no agent.
    private func done(_ item: TaskSuggestion) { try? tasks.done(item.id, agent: nil) }

    private func remove(_ item: TaskSuggestion) { try? tasks.remove(RemoveSuggestionRequest(id: item.id), agent: nil) }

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

/// One line per item. The Done circle takes the item off the list, Open shows only for an item with a link, and Remove shows when the
/// pointer is over the row.
private struct InboxRow: View {
    let item: TaskSuggestion
    let onDone: () -> Void
    let onRemove: () -> Void
    let onOpenURL: (URL) -> Void
    let onShow: () -> Void
    /// Set for an item the weekly review filed.
    var onAutomate: (() -> Void)?
    /// Another row in the list has "Automate this", so every row keeps the wider action column and the times line up.
    var wideAction = false

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onDone) {
                Image(systemName: "circle").scaledFont(16).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Mark this item done and take it off the list")
            .accessibilityLabel("Done")
            Text(item.title).scaledFont(13, weight: .medium).lineLimit(1)
            if let others = item.otherSourcesLabel {
                Text(others).scaledFont(12).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
            }
            Spacer(minLength: 8)
            ForEach(item.labels.prefix(3), id: \.self) { label in
                Chip(text: label, tint: .accentColor).lineLimit(1)
            }
            if let due = item.due {
                Text("Due \(due)").scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(TaskTime.relative(item.created)).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
            Group {
                if let onAutomate {
                    Button("Automate this", action: onAutomate)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .help("Open a chat that proposes an automation or skill for this routine. Nothing is created until you agree.")
                } else if let url = item.openURL {
                    Button { onOpenURL(url) } label: {
                        HStack(spacing: 3) {
                            Text("Open")
                            Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("Open \(url.host ?? "the link")")
                } else {
                    Color.clear
                }
            }
            .frame(width: onAutomate == nil && !wideAction ? 66 : 104, alignment: .trailing)
            Button(action: onRemove) {
                Image(systemName: SharedSymbols.removeAttachment).font(.system(size: 10, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .help("Remove")
            .accessibilityLabel("Remove")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.09 : 0.05)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onShow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.title)
        .accessibilityAction(named: "Show details", onShow)
    }
}

private struct InboxResolvedRow: View {
    let record: ResolvedSuggestion
    let onShow: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark").scaledFont(12, weight: .bold).foregroundStyle(.green).frame(width: 16)
                .accessibilityHidden(true)
            Text(record.title).scaledFont(13, weight: .medium).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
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

// MARK: - Item page

/// The header card of an open item: the title, the line that says where it came from, and Done, Remove and Open.
private struct InboxItemHeader: View {
    let item: TaskSuggestion
    /// The title in runs, with the names of memory pages as links.
    let title: [InboxTextSegment]
    let onDone: () -> Void
    let onRemove: () -> Void
    let onEdit: () -> Void
    let onOpenURL: (URL) -> Void
    let onOpenChat: (String) -> Void
    var onAutomate: (() -> Void)?

    /// The title with each mention a link. The words stay as written.
    private static func linked(_ runs: [InboxTextSegment]) -> AttributedString {
        var text = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if let page = run.page, let url = InboxMentionLink.url(page: page) { piece.link = url }
            text += piece
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.linked(title)).scaledFont(24, weight: .bold).textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { MemoryLinkRouter.handle($0) ? .handled : .systemAction })
            InboxOriginText(line: item.originLine, time: InboxTime.arrived(item.created), onOpenChat: onOpenChat)
            if let due = item.due, !due.isEmpty {
                Label("Due \(due)", systemImage: "calendar").scaledFont(12).foregroundStyle(.secondary)
            }
            if !item.labels.isEmpty {
                FlowLayout(spacing: 6) { ForEach(item.labels, id: \.self) { Chip(text: $0, tint: .accentColor) } }
            }
            HStack(spacing: 6) {
                Button("Edit", action: onEdit).help("Change the title, description, due date and labels")
                if let onAutomate {
                    Button("Automate this", action: onAutomate)
                        .buttonStyle(.borderedProminent)
                        .help("Open a chat that proposes an automation or skill for this routine. Nothing is created until you agree.")
                }
                Button("Done", action: onDone).help("Mark this item done and take it off the list")
                Button("Remove", action: onRemove).help("Take this item off the list")
                if let url = item.openURL {
                    Button { onOpenURL(url) } label: {
                        HStack(spacing: 3) {
                            Text("Open")
                            Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .help("Open \(url.host ?? "the link")")
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardMaterial()
    }
}

/// The header card of a resolved item: who resolved it and when, the title, and where it came from.
private struct InboxResolvedHeader: View {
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
private struct InboxOriginText: View {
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
private struct InboxSourcesSection: View {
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
