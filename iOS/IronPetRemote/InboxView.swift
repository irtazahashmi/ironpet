import IronPetKit
import SwiftUI

/// What the Add and Edit sheet is for. An edit names the item, so the sheet keeps it when the list reloads under it.
private enum InboxFormTarget: Identifiable {
    case add
    case edit(RemoteSuggestion)

    var id: String {
        switch self {
        case .add: return "add"
        case .edit(let item): return "edit-" + item.id
        }
    }
}

/// A screen pushed on the Inbox tab: an item, or the memory page one of its names links to.
private enum InboxStop: Hashable {
    case item(String)
    case page(String)
}

/// The Inbox tab: the Mac's open items in one group for each place they came from, newest first. A row has the Done circle, the title,
/// when it arrived and, for an item with a link, an Open button. Swiping a row offers Edit and Remove. Tapping it opens the item page.
/// The plus button adds a task, and the chips above the list filter by one label.
struct InboxView: View {
    let model: InboxModel
    /// Opens the memory page a name in an item links to. Nil where the phone has no memory model to show one.
    var memory: MemoryModel?
    var onShowChat: () -> Void = {}

    @State fileprivate var path: [InboxStop] = []
    @State private var form: InboxFormTarget?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Group {
                    ForEach(model.groups, id: \.kind) { group in
                        if group.added.isEmpty {
                            Section {
                                ForEach(group.items) { inboxRow($0) }
                            } header: {
                                if model.grouping.showsHeadings {
                                    InboxGroupTitle(symbol: group.symbol, title: group.title, count: group.items.count)
                                }
                            }
                        } else {
                            ForEach(Array(group.added.enumerated()), id: \.offset) { offset, run in
                                Section {
                                    ForEach(run.items) { inboxRow($0) }
                                } header: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        if offset == 0 { InboxGroupTitle(symbol: group.symbol, title: group.title, count: group.items.count) }
                                        Text("\(run.title) \(run.items.count)").font(.footnote).foregroundStyle(.secondary)
                                            .accessibilityAddTraits(.isHeader)
                                    }
                                }
                            }
                        }
                    }
                    if model.loaded, model.items.isEmpty, !model.lastRefreshFailed {
                        ContentUnavailableView("Inbox is empty", systemImage: SharedSymbols.tasks, description: Text("Items from meetings and automations show up here. Tap + to add one."))
                    } else if model.shownItems.isEmpty, !model.items.isEmpty {
                        ContentUnavailableView("No tasks with this label", systemImage: "tag")
                    }
                }
                .listRowBackground(SharedTheme.card)
            }
            .refreshable { await model.reload() }
            .safeAreaInset(edge: .top, spacing: 0) {
                LabelFilterBar(labels: model.labelsInUse, selection: Bindable(model).labelFilter)
            }
            .navigationTitle("Inbox")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Group", selection: Bindable(model).grouping) {
                            ForEach(InboxGroupingMode.allCases, id: \.self) { mode in
                                Label(mode.title, systemImage: mode.symbol).tag(mode)
                            }
                        }
                    } label: { Image(systemName: model.grouping.symbol) }
                        .accessibilityLabel("Group the Inbox")
                        .accessibilityValue(model.grouping.title)
                        .accessibilityIdentifier("inbox-grouping")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { form = .add } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add task")
                        .accessibilityIdentifier("inbox-add")
                }
            }
            .sheet(item: $form) { target in InboxFormSheet(target: target, model: model) }
            .navigationDestination(for: InboxStop.self) { stop in
                switch stop {
                case .item(let id): InboxItemPage(id: id, model: model, onShowChat: onShowChat)
                case .page(let ref): if let memory { MemoryPageView(model: memory, id: ref) }
                }
            }
            .onChange(of: model.focusItem) { openFocusedItem() }
            .onAppear { openFocusedItem() }
            .themedScreen()
            .fullPageLoadError(model)
            .alert("Could not update the Inbox", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        // A tap on a name in an item opens that memory page. On the stack, so a pushed page inherits it.
        .environment(\.openURL, OpenURLAction { url in
            guard memory != nil, let ref = MemoryMentionLink.page(from: url) else { return .systemAction }
            path.append(.page(ref))
            return .handled
        })
        .task { model.start() }
    }
}

extension InboxView {
    fileprivate func inboxRow(_ item: RemoteSuggestion) -> some View {
        InboxRow(item: item, model: model, onShow: { path.append(.item(item.id)) }, onEdit: { form = .edit(item) })
    }

    /// Pushes the item a memory page asked for. The item may not be in the list yet when the tab was never shown, so it is pushed by id
    /// and its page closes itself if the item is gone.
    fileprivate func openFocusedItem() {
        guard let id = model.focusItem else { return }
        model.focusItem = nil
        path.append(.item(id))
    }
}

private struct InboxGroupTitle: View {
    let symbol: String
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title.uppercased())
            Text("\(count)").foregroundStyle(.tertiary)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// An Open button for an item with a link. The same pill on the row and on the item page.
private struct OpenPill: View {
    let url: URL
    var identifier: String

    var body: some View {
        Link(destination: url) {
            Text("Open")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Open \(url.host ?? "link")")
        .accessibilityIdentifier(identifier)
    }
}

struct InboxRow: View {
    let item: RemoteSuggestion
    let model: InboxModel
    let onShow: () -> Void
    var onEdit: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            Button { Task { await model.done(item) } } label: {
                Image(systemName: "circle").font(.title2).foregroundStyle(.secondary).frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Done")
            .accessibilityIdentifier("done-\(item.id)")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.linkedTitle).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                if !item.labels.isEmpty {
                    Label(item.labels.joined(separator: ", "), systemImage: "tag").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityIdentifier("labels-\(item.id)")
                }
            }
            Spacer(minLength: 4)
            if let url = item.openURL { OpenPill(url: url, identifier: "source-\(item.id)") }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: onShow)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Remove", role: .destructive) { Task { await model.remove(item) } }
                .accessibilityIdentifier("remove-\(item.id)")
            Button("Edit", action: onEdit).tint(.accentColor)
                .accessibilityIdentifier("edit-\(item.id)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show details", onShow)
        .accessibilityAction(named: "Edit", onEdit)
        .accessibilityIdentifier("inbox-\(item.id)")
    }

    private var subtitle: String {
        let age = item.created.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let due = item.due.flatMap { $0.isEmpty ? nil : "Due \($0)" }
        return [age, due, item.otherSourcesLabel].compactMap { $0 }.joined(separator: " · ")
    }
}

/// An item in full: the title, where it came from, Done, Remove and Open, then the notes and the sources.
struct InboxItemPage: View {
    let id: String
    let model: InboxModel
    var onShowChat: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editing: RemoteSuggestion?

    var body: some View {
        if let item = model.items.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(item)
                    if !item.shownNotes.isEmpty {
                        section("Notes") { Text(item.linkedNotes).frame(maxWidth: .infinity, alignment: .leading).padding(16) }
                    }
                    sources(item)
                }
                .padding(16)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") { editing = item }.accessibilityIdentifier("page-edit")
                }
            }
            .sheet(item: $editing) { item in InboxFormSheet(target: .edit(item), model: model) }
            .themedScreen()
        } else {
            // The item was done or removed on the Mac or on this phone while the page was open.
            Color.clear.onAppear { dismiss() }
        }
    }

    private func header(_ item: RemoteSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(item.linkedTitle).font(.title2.weight(.bold)).textSelection(.enabled)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: item.originLine.symbol).font(.footnote).accessibilityHidden(true)
                Text(InboxChatLink.text(item.originLine, time: item.created.formatted(.dateTime.day().month(.abbreviated).hour().minute())))
                    .font(.subheadline)
                    .environment(\.openURL, OpenURLAction { url in show(url) })
            }
            .foregroundStyle(.secondary)
            if let due = item.due, !due.isEmpty {
                Label("Due \(due)", systemImage: "calendar").font(.subheadline).foregroundStyle(.secondary)
            }
            if !item.labels.isEmpty {
                Label(item.labels.joined(separator: ", "), systemImage: "tag").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("page-labels")
            }
            HStack(spacing: 10) {
                Button("Done") { Task { await model.done(item) } }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("page-done")
                Button("Remove") { Task { await model.remove(item) } }
                    .buttonStyle(.bordered).accessibilityIdentifier("page-remove")
                Spacer()
                if let url = item.openURL { OpenPill(url: url, identifier: "page-open") }
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func sources(_ item: RemoteSuggestion) -> some View {
        let rows = item.sourceRows
        if !rows.isEmpty {
            section("Sources") {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().padding(.leading, 48) }
                        HStack(spacing: 12) {
                            Image(systemName: row.symbol).frame(width: 24).foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(row.title)
                            Spacer(minLength: 8)
                            if let title = row.actionTitle { rowLink(row, title) }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                    }
                }
            }
        }
    }

    @ViewBuilder private func rowLink(_ row: InboxSourceRow, _ title: String) -> some View {
        switch row.action {
        case .openURL(let url): Link(title, destination: url).lineLimit(1).truncationMode(.tail)
        case .showChat(let thread): Button(title) { Task { if await model.showChat(thread) { onShowChat() } } }
        case .openMeeting, .none: EmptyView()
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 16)
            content().background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func show(_ url: URL) -> OpenURLAction.Result {
        guard let thread = InboxChatLink.thread(from: url) else { return .discarded }
        Task { if await model.showChat(thread) { onShowChat() } }
        return .handled
    }
}

/// The sheet for adding a task or editing one. It saves through the model, so the Mac validates and stores it.
private struct InboxFormSheet: View {
    let target: InboxFormTarget
    let model: InboxModel

    var body: some View {
        switch target {
        case .add:
            InboxFormView(heading: "Add task", usedLabels: model.labelsInUse) { await model.save($0, editing: nil) }
        case .edit(let item):
            InboxFormView(heading: "Edit task", form: item.form, usedLabels: model.labelsInUse) { await model.save($0, editing: item) }
        }
    }
}
