import IronPetKit
import SwiftUI

/// A screen pushed on the Inbox tab: the memory page one of an item's names links to.
private enum InboxStop: Hashable {
    case page(String)
}

/// The item whose details sheet is open. The sheet reads the item by id, so it follows the list when it reloads.
private struct InboxDetail: Identifiable {
    let id: String
}

/// The Inbox tab as a task list: the open items in groups, each with a round checkbox that crosses it out in place (a second tap
/// reopens it), the "Add a task" bar above the tab bar, a details sheet on a tap and Date and Remove on a swipe to the left.
/// Resolved today lists what was done on the phone today. The chips above the list filter by one label.
struct InboxView: View {
    let model: InboxModel
    /// Opens the memory page a name in an item links to. Nil where the phone has no memory model to show one.
    var memory: MemoryModel?
    var onShowChat: () -> Void = {}

    @State fileprivate var path: [InboxStop] = []
    @State private var detail: InboxDetail?
    @State private var adding = false
    @State private var dateTarget: RemoteSuggestion?
    @State private var pickingDate: RemoteSuggestion?
    @State private var resolvedOpen = true

    var body: some View {
        NavigationStack(path: $path) {
            list
                .refreshable { await model.reload() }
                .safeAreaInset(edge: .top, spacing: 0) {
                    LabelFilterBar(labels: model.labelsInUse, selection: Bindable(model).labelFilter)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
                .navigationTitle("Inbox")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) { header }
                    ToolbarItem(placement: .topBarLeading) { groupingMenu }
                }
                .sheet(item: $detail) { stop in
                    InboxDetailsSheet(id: stop.id, model: model, onShowChat: { detail = nil; onShowChat() })
                }
                .sheet(item: $pickingDate) { item in
                    InboxDatePickerSheet(title: item.title) { date in
                        pickingDate = nil
                        if let date { Task { _ = await model.setDue(item, .date(date)) } }
                    }
                }
                .confirmationDialog("Change date", isPresented: Binding(get: { dateTarget != nil }, set: { if !$0 { dateTarget = nil } }),
                                    titleVisibility: .visible, presenting: dateTarget) { item in
                    Button("Today") { Task { _ = await model.setDue(item, .today) } }.accessibilityIdentifier("date-today")
                    Button("Tomorrow") { Task { _ = await model.setDue(item, .tomorrow) } }.accessibilityIdentifier("date-tomorrow")
                    Button("Pick a date") { pickingDate = item }.accessibilityIdentifier("date-pick")
                    Button("No due date") { Task { _ = await model.setDue(item, .none) } }.accessibilityIdentifier("date-none")
                } message: { item in
                    Text(item.title)
                }
                .navigationDestination(for: InboxStop.self) { stop in
                    switch stop {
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
            detail = nil
            path.append(.page(ref))
            return .handled
        })
        .task { model.start() }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 0) {
            Text("Inbox").font(.headline)
            Text("\(model.openCount) open").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("inbox-open-count")
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var groupingMenu: some View {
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

    // MARK: List

    private var list: some View {
        let list = model.list
        return List {
            Group {
                ForEach(list.groups, id: \.kind) { group in
                    if group.added.isEmpty {
                        Section {
                            ForEach(group.items) { row($0, in: group) }
                        } header: {
                            if model.grouping.showsHeadings {
                                InboxGroupTitle(symbol: group.symbol, title: group.title, count: list.count(of: group))
                            }
                        }
                    } else {
                        ForEach(Array(group.added.enumerated()), id: \.offset) { offset, run in
                            Section {
                                ForEach(run.items) { row($0, in: group) }
                            } header: {
                                VStack(alignment: .leading, spacing: 4) {
                                    if offset == 0 { InboxGroupTitle(symbol: group.symbol, title: group.title, count: list.count(of: group)) }
                                    Text("\(run.title) \(run.items.filter { !list.tickedIDs.contains($0.id) }.count)").font(.footnote).foregroundStyle(.secondary)
                                        .accessibilityAddTraits(.isHeader)
                                }
                            }
                        }
                    }
                }
                if model.loaded, model.items.isEmpty, list.tickedIDs.isEmpty, !model.lastRefreshFailed {
                    ContentUnavailableView("Inbox is empty", systemImage: SharedSymbols.tasks, description: Text("Items from meetings and automations show up here. Use Add a task to add one."))
                } else if model.shownItems.isEmpty, list.tickedIDs.isEmpty, !model.items.isEmpty {
                    ContentUnavailableView("No tasks with this label", systemImage: "tag")
                }
                resolvedSection
            }
            .listRowBackground(SharedTheme.card)
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            // The list dims while the short form is open. A tap on it cancels the form.
            if adding {
                Color.black.opacity(0.35).ignoresSafeArea().onTapGesture { adding = false }.accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var resolvedSection: some View {
        let rows = model.resolvedToday
        if !rows.isEmpty {
            Section {
                if resolvedOpen {
                    ForEach(rows) { entry in
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.secondary).frame(width: 32, height: 32)
                                .accessibilityHidden(true)
                            Text(entry.title).strikethrough().foregroundStyle(.secondary).lineLimit(2)
                            Spacer(minLength: 4)
                            Text(entry.resolved.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.tertiary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(entry.title), done at \(entry.resolved.formatted(date: .omitted, time: .shortened))")
                        .accessibilityIdentifier("resolved-\(entry.id)")
                    }
                }
            } header: {
                Button { withAnimation { resolvedOpen.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").accessibilityHidden(true)
                        Text("RESOLVED TODAY")
                        Text("\(rows.count)").foregroundStyle(.tertiary)
                        Image(systemName: resolvedOpen ? "chevron.down" : "chevron.right").font(.caption2).accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Resolved today, \(rows.count)")
                .accessibilityValue(resolvedOpen ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("inbox-resolved")
            }
        }
    }

    private func row(_ item: RemoteSuggestion, in group: InboxGroup<RemoteSuggestion>) -> some View {
        InboxRow(item: item, text: model.row(item, in: group), model: model,
                 onShow: { detail = InboxDetail(id: item.id) }, onDate: { dateTarget = item })
    }

    // MARK: Add a task

    private var bottomBar: some View {
        Group {
            if adding {
                InboxAddPanel(model: model) { adding = false }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                Button { withAnimation(.snappy(duration: 0.2)) { adding = true } } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "plus").font(.title3)
                        Text("Add a task").font(.title3)
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .frame(height: 48)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add a task")
                .accessibilityIdentifier("inbox-add-bar")
            }
        }
    }

    /// Opens the details sheet of the item a memory page asked for. The item may not be in the list yet when the tab was never shown, so
    /// the sheet reads it by id and closes itself if the item is gone.
    fileprivate func openFocusedItem() {
        guard let id = model.focusItem else { return }
        model.focusItem = nil
        detail = InboxDetail(id: id)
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

/// An Open button for an item with a link.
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

/// The round checkbox. Open it is a circle, ticked it is a check.
private struct InboxCheckbox: View {
    let ticked: Bool
    let label: String
    var identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: ticked ? "checkmark" : "circle")
                .font(ticked ? .body.weight(.semibold) : .title2)
                .foregroundStyle(ticked ? Color.primary : Color.secondary)
                .frame(width: 32, height: 32)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct InboxRow: View {
    let item: RemoteSuggestion
    let text: InboxPhoneRow
    let model: InboxModel
    let onShow: () -> Void
    let onDate: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            InboxCheckbox(ticked: text.ticked, label: text.checkboxLabel, identifier: "done-\(item.id)") { Task { await model.toggle(item) } }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.linkedTitle).lineLimit(2)
                    .strikethrough(text.ticked)
                    .foregroundStyle(text.ticked ? Color.secondary : Color.primary)
                HStack(spacing: 8) {
                    if let due = text.due {
                        Text(due).foregroundStyle(text.overdue && !text.ticked ? Color.red : Color.secondary)
                            .accessibilityIdentifier("due-\(item.id)")
                    }
                    Text(text.detail).foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if !text.ticked {
                if let label = item.labels.first {
                    Text(label).font(.subheadline.weight(.medium)).lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                        .accessibilityLabel("Label \(item.labels.joined(separator: ", "))")
                        .accessibilityIdentifier("labels-\(item.id)")
                }
                if let url = item.openURL { OpenPill(url: url, identifier: "source-\(item.id)") }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: onShow)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !text.ticked {
                Button("Remove", role: .destructive) { Task { await model.remove(item) } }
                    .accessibilityIdentifier("remove-\(item.id)")
                Button("Date", action: onDate).tint(.accentColor)
                    .accessibilityIdentifier("date-\(item.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show details", onShow)
        .accessibilityAction(named: "Change date", onDate)
        .accessibilityAction(named: "Remove") { Task { await model.remove(item) } }
        .accessibilityIdentifier("inbox-\(item.id)")
    }
}

// MARK: Add a task

/// The short form over the keyboard: a title, notes, the Today, Tomorrow, Pick a date and Label chips, Cancel and Add task.
private struct InboxAddPanel: View {
    let model: InboxModel
    let close: () -> Void

    @State private var state = InboxPhoneQuickAdd()
    @State private var pickedDate = Date()
    @State private var showsDate = false
    @State private var showsLabel = false
    @State private var typedLabel = ""
    @State private var error: String?
    @State private var saving = false
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Task", text: $state.title)
                .font(.title3)
                .focused($titleFocused)
                .submitLabel(.done)
                .onSubmit { Task { await add() } }
                .accessibilityIdentifier("inbox-add-title")
            TextField("Notes", text: $state.notes, axis: .vertical)
                .lineLimit(1...3)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("inbox-add-notes")
            chips
            if showsDate {
                DatePicker("Due", selection: $pickedDate, displayedComponents: .date)
                    .onChange(of: pickedDate) { _, date in state.set(.date(date)) }
                    .accessibilityIdentifier("inbox-add-date")
            }
            if showsLabel { labelRow }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("inbox-add-error")
            }
            HStack {
                Button("Cancel") { close() }.accessibilityIdentifier("inbox-add-cancel")
                Spacer()
                Button { Task { await add() } } label: {
                    Text("Add task").font(.headline).padding(.horizontal, 20).padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(!state.canAdd || saving)
                .accessibilityIdentifier("inbox-add-save")
            }
        }
        .padding(16)
        .background(.regularMaterial)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox-add-panel")
        .task { titleFocused = true }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip("Today", on: state.due == .today, id: "inbox-add-today") { showsDate = false; state.toggle(.today) }
                chip("Tomorrow", on: state.due == .tomorrow, id: "inbox-add-tomorrow") { showsDate = false; state.toggle(.tomorrow) }
                chip("Pick a date", on: { if case .date? = state.due { return true } else { return false } }(), id: "inbox-add-pick") {
                    showsDate.toggle()
                    state.set(showsDate ? .date(pickedDate) : nil)
                }
                chip(state.labels.isEmpty ? "Label" : state.labels.joined(separator: ", "), on: !state.labels.isEmpty, id: "inbox-add-label") { showsLabel.toggle() }
            }
        }
    }

    private func chip(_ title: String, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(on ? Color.accentColor.opacity(0.28) : Color.secondary.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private var labelRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Add a label", text: $typedLabel)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onSubmit(addTypedLabel)
                    .accessibilityIdentifier("inbox-add-label-field")
                Button("Add", action: addTypedLabel)
                    .disabled(typedLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            let used = InboxLabels.suggestions(typed: typedLabel, used: model.labelsInUse, chosen: state.labels)
            if !used.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(used.prefix(8), id: \.self) { label in
                            Button(label) { state.addLabel(label) }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func addTypedLabel() {
        state.addLabel(typedLabel)
        typedLabel = ""
    }

    private func add() async {
        guard state.canAdd, !saving else { return }
        if !typedLabel.trimmingCharacters(in: .whitespaces).isEmpty { addTypedLabel() }
        saving = true
        error = await model.save(state.form(now: model.now(), calendar: model.calendar), editing: nil)
        saving = false
        if error == nil { close() }
    }
}

// MARK: Date

/// A graphical calendar for "Pick a date" from the swipe action.
private struct InboxDatePickerSheet: View {
    let title: String
    let done: (Date?) -> Void
    @State private var date = Date()

    var body: some View {
        NavigationStack {
            DatePicker("Due", selection: $date, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .padding(.horizontal)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(nil) }.accessibilityIdentifier("date-cancel") }
                    ToolbarItem(placement: .confirmationAction) { Button("Set date") { done(date) }.accessibilityIdentifier("date-set") }
                }
        }
        .presentationDetents([.medium])
    }
}

// MARK: Details

/// A task in full, in a sheet: where it came from, the checkbox and the title, the description, Due, Labels and Source, the other
/// sources, and Done and Remove at the bottom. The title and the description are edited in place and saved when the field is left.
private struct InboxDetailsSheet: View {
    let id: String
    let model: InboxModel
    var onShowChat: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var notes = ""
    @State private var loaded = false
    @State private var showsLabels = false
    @State private var typedLabel = ""
    @State private var pickingDate = false
    @State private var pickedDate = Date()
    @FocusState private var focus: Field?

    private enum Field { case title, notes, label }

    var body: some View {
        if let item = model.item(id) {
            let ticked = model.isTicked(id)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        topLine(item)
                        titleRow(item, ticked: ticked)
                        TextField("Description", text: $notes, axis: .vertical)
                            .focused($focus, equals: .notes)
                            .font(.title3)
                            .disabled(ticked)
                            .accessibilityIdentifier("details-notes")
                        card(item, ticked: ticked)
                        if item.sourceRows.count > 1 { sources(item) }
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                buttons(item, ticked: ticked)
            }
            .onAppear { if !loaded { title = item.title; notes = item.shownNotes; loaded = true } }
            .onChange(of: focus) { old, _ in if old != nil { Task { await commit(item) } } }
            .onDisappear { Task { await commit(item) } }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inbox-details")
        } else {
            // The item was done elsewhere, removed, or reopened under a new id while the sheet was open.
            Color.clear.onAppear { dismiss() }
        }
    }

    private func topLine(_ item: RemoteSuggestion) -> some View {
        HStack(alignment: .top) {
            Text(InboxChatLink.text(item.originLine, time: item.created.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .environment(\.openURL, OpenURLAction { url in show(url) })
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(.primary).frame(width: 32, height: 32) }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("details-close")
        }
    }

    private func titleRow(_ item: RemoteSuggestion, ticked: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { Task { await commit(item); await model.toggle(item) } } label: {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle").font(.system(size: 30, weight: .light)).foregroundStyle(ticked ? Color.accentColor : Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(ticked ? "Reopen" : "Mark done")
            .accessibilityIdentifier("details-check")
            TextField("Title", text: $title, axis: .vertical)
                .focused($focus, equals: .title)
                .font(.title2.weight(.bold))
                .strikethrough(ticked)
                .disabled(ticked)
                .submitLabel(.done)
                .onSubmit { Task { await commit(item) } }
                .accessibilityIdentifier("details-title")
        }
    }

    private func card(_ item: RemoteSuggestion, ticked: Bool) -> some View {
        let due = InboxDueText.make(item.due, now: model.now(), calendar: model.calendar)
        return VStack(spacing: 0) {
            HStack {
                Text("Due")
                Spacer()
                Menu {
                    Button("Today") { Task { _ = await model.setDue(item, .today) } }
                    Button("Tomorrow") { Task { _ = await model.setDue(item, .tomorrow) } }
                    Button("Pick a date") { pickedDate = item.form.dueDate ?? Date(); pickingDate = true }
                    Button("No due date") { Task { _ = await model.setDue(item, .none) } }
                } label: {
                    Text(due.text ?? "Add a date").foregroundStyle(due.overdue ? Color.red : Color.accentColor)
                }
                .disabled(ticked)
                .accessibilityIdentifier("details-due")
            }
            .padding(16)
            Divider().padding(.leading, 16)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Labels")
                    Spacer()
                    Button { showsLabels.toggle(); if showsLabels { focus = .label } } label: {
                        Text(item.labels.isEmpty ? "Add a label" : item.labels.joined(separator: ", ")).foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(ticked)
                    .accessibilityIdentifier("details-labels")
                }
                if showsLabels { labelEditor(item) }
            }
            .padding(16)
            if let url = item.openURL {
                Divider().padding(.leading, 16)
                HStack {
                    Text("Source")
                    Spacer()
                    Link("Open source", destination: url).accessibilityIdentifier("details-source")
                }
                .padding(16)
            }
        }
        .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $pickingDate) {
            InboxDatePickerSheet(title: item.title) { date in
                pickingDate = false
                if let date { Task { _ = await model.setDue(item, .date(date)) } }
            }
        }
    }

    private func labelEditor(_ item: RemoteSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(item.labels, id: \.self) { label in
                HStack {
                    Text(label)
                    Spacer()
                    Button { Task { await setLabels(item, item.labels.filter { !InboxLabels.contains([$0], label) }) } } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove label \(label)")
                }
            }
            HStack {
                TextField("Add a label", text: $typedLabel)
                    .focused($focus, equals: .label)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .onSubmit { Task { await addLabel(item) } }
                    .accessibilityIdentifier("details-label-field")
                Button("Add") { Task { await addLabel(item) } }.disabled(typedLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            let used = InboxLabels.suggestions(typed: typedLabel, used: model.labelsInUse, chosen: item.labels)
            ForEach(used.prefix(6), id: \.self) { label in
                Button { Task { await setLabels(item, item.labels + [label]) } } label: { Label(label, systemImage: "plus.circle").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
        }
    }

    private func sources(_ item: RemoteSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SOURCES").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 16)
            VStack(spacing: 0) {
                ForEach(Array(item.sourceRows.enumerated()), id: \.offset) { index, row in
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
            .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    @ViewBuilder private func rowLink(_ row: InboxSourceRow, _ title: String) -> some View {
        switch row.action {
        case .openURL(let url): Link(title, destination: url).lineLimit(1).truncationMode(.tail)
        case .showChat(let thread): Button(title) { Task { if await model.showChat(thread) { onShowChat() } } }
        case .openMeeting, .none: EmptyView()
        }
    }

    private func buttons(_ item: RemoteSuggestion, ticked: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await commit(item); if ticked { await model.reopen(item.id) } else { await model.done(item); dismiss() } }
            } label: {
                Text(ticked ? "Reopen" : "Done").font(.headline).frame(maxWidth: .infinity).frame(height: 50)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier(ticked ? "details-reopen" : "details-done")
            if !ticked {
                Button(role: .none) {
                    Task { await model.remove(item); dismiss() }
                } label: {
                    Text("Remove").font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
                .accessibilityIdentifier("details-remove")
            }
        }
        .buttonBorderShape(.capsule)
        .padding(16)
    }

    // MARK: Saving

    /// Saves the title and the description when they changed. A blank title puts the old one back.
    private func commit(_ item: RemoteSuggestion) async {
        guard loaded, !model.isTicked(item.id), let current = model.item(item.id) else { return }
        var form = current.form
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { title = current.title; return }
        guard clean != current.title || notes != current.shownNotes else { return }
        form.title = clean
        form.notes = notes
        if let error = await model.save(form, editing: current) { model.errorMessage = error }
    }

    private func setLabels(_ item: RemoteSuggestion, _ labels: [String]) async {
        var form = item.form
        form.labels = InboxLabels.clean(labels)
        if let error = await model.save(form, editing: item) { model.errorMessage = error }
    }

    private func addLabel(_ item: RemoteSuggestion) async {
        let text = typedLabel
        typedLabel = ""
        await setLabels(item, item.labels + [text])
    }

    private func show(_ url: URL) -> OpenURLAction.Result {
        guard let thread = InboxChatLink.thread(from: url) else { return .discarded }
        Task { if await model.showChat(thread) { onShowChat() } }
        return .handled
    }
}
