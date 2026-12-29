import IronPetKit
import SwiftUI

/// Memory: the pages Ghost keeps about people, projects and tools. The More tab owns the navigation stack, so a page opens as
/// `MoreDestination.memoryPage` and a link inside a page pushes the next one.
struct MemoryView: View {
    @Bindable var model: MemoryModel
    @Environment(\.petName) private var petName
    @State private var pendingForget: RemoteMemoryRow?
    @State private var adding = false

    var body: some View {
        List {
            Group {
                if let message = model.errorMessage {
                    Label(message, systemImage: SharedSymbols.warning).foregroundStyle(.orange).accessibilityIdentifier("memory-error")
                }
                chips
                if let list = model.list {
                    ForEach(list.pages) { row in
                        NavigationLink(value: MoreDestination.memoryPage(row.id)) { MemoryRowView(row: row, needle: model.query) }
                            .accessibilityIdentifier("memory-row-\(row.id)")
                            .swipeActions {
                                Button("Forget", role: .destructive) { pendingForget = row }
                            }
                    }
                    if list.pages.isEmpty { empty(list) }
                }
            }
            .listRowBackground(SharedTheme.card)
        }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .searchable(text: $model.query, prompt: "Search pages and facts")
        .refreshable { await model.refresh() }
        .task(id: model.query) {
            guard model.loaded else { return }
            try? await Task.sleep(for: MemoryModel.debounce)
            if !Task.isCancelled { await model.reload() }
        }
        .task { model.start() }
        .toolbar {
            Button { adding = true } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add note")
                .accessibilityIdentifier("memory-add")
        }
        .sheet(isPresented: $adding) {
            MemoryNoteFormView(heading: "Add note", askTitle: true, text: "") { title, text in
                await model.addNote(text, page: nil, title: title)
            }
        }
        .confirmationDialog("Forget \(pendingForget?.name ?? "this page")?", isPresented: Binding(get: { pendingForget != nil },
                                                                                               set: { if !$0 { pendingForget = nil } }),
                            titleVisibility: .visible) {
            Button("Forget page", role: .destructive) {
                if let row = pendingForget { Task { await model.forgetPage(row.id) } }
                pendingForget = nil
            }
        } message: {
            Text("Forgets every fact on the page and its links. This cannot be undone.")
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RemoteMemoryFilter.allCases, id: \.self) { chip in
                    Button { Task { await model.select(chip) } } label: {
                        Text(chip.title).font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 6)
                            .foregroundStyle(model.filter == chip ? Color.white : Color.primary)
                            .background(Capsule().fill(model.filter == chip ? Color.accentColor : Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.filter == chip ? .isSelected : [])
                    .accessibilityIdentifier("memory-chip-\(chip.rawValue)")
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
    }

    @ViewBuilder private func empty(_ list: RemoteMemoryList) -> some View {
        if model.query.isEmpty, model.filter == .all {
            ContentUnavailableView("No pages yet", systemImage: SharedSymbols.memory,
                                   description: Text("\(PetDisplayName.capitalized(petName)) writes a page for each person, project and tool it learns about from your chats, meetings and inbox."))
        } else if model.query.isEmpty {
            ContentUnavailableView("No \(model.filter.rawValue) yet", systemImage: SharedSymbols.memory)
        } else {
            ContentUnavailableView {
                Label("No match", systemImage: "magnifyingglass")
            } description: {
                Text("No \(model.filter == .all ? "pages" : model.filter.rawValue) match \"\(model.query)\"." + (list.otherMatches.isEmpty ? "" : " \(list.otherMatches.values.reduce(0, +)) in another type."))
            } actions: {
                if model.filter != .all { Button("Show in All") { Task { await model.select(model.filter) } } }
            }
            .accessibilityIdentifier("memory-no-results")
        }
    }
}

private struct MemoryRowView: View {
    let row: RemoteMemoryRow
    let needle: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: MemoryType.symbol(row.type)).foregroundStyle(Color.accentColor).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name).font(.headline).lineLimit(1)
                    MemoryTypeBadge(text: row.typeLabel)
                }
                Text(row.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                Text("\(row.factCount) fact\(row.factCount == 1 ? "" : "s")" + (row.updated.map { " · " + MemoryDay.label($0) } ?? ""))
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The form that adds a note to memory or edits one: a page title (only when adding from the list) and the note. `save` gets the title
/// and the text and returns nil when it worked, otherwise the sentence to show under the fields, with the form still open.
struct MemoryNoteFormView: View {
    let heading: String
    let askTitle: Bool
    let save: (String, String) async -> String?

    @State private var title = ""
    @State private var text: String
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(heading: String, askTitle: Bool, text: String, save: @escaping (String, String) async -> String?) {
        self.heading = heading
        self.askTitle = askTitle
        self.save = save
        _text = State(initialValue: text)
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!askTitle || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if askTitle { TextField("Page title", text: $title).accessibilityIdentifier("memory-title-field") }
                    TextField("Note", text: $text, axis: .vertical).lineLimit(3...8).accessibilityIdentifier("memory-note-field")
                } footer: {
                    if askTitle { Text("A note goes on the page with this title. A new title makes a new page.") }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("memory-note-error") }
                }
            }
            .navigationTitle(heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("memory-note-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await submit() } }.disabled(!canSave || saving).accessibilityIdentifier("memory-note-save")
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .accessibilityIdentifier("memory-note-form")
    }

    private func submit() async {
        saving = true
        error = await save(title, text)
        saving = false
        if error == nil { dismiss() }
    }
}

struct MemoryTypeBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
            .padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill(Color.accentColor.opacity(0.14)))
    }
}

enum MemoryType {
    static func symbol(_ type: String) -> String {
        switch type {
        case "me": return "person.crop.circle"
        case "person": return "person"
        case "project": return "folder"
        case "org": return "building.2"
        case "tool": return "hammer"
        default: return "number"
        }
    }
}

private struct OpenInboxItemKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Opens an inbox item from a memory page's Inbox list. The tabs set it to switch to the Inbox tab and push the item.
    var openInboxItem: (String) -> Void {
        get { self[OpenInboxItemKey.self] }
        set { self[OpenInboxItemKey.self] = newValue }
    }
}

/// One page in full: facts (pinned first), the facts it replaced, and links that push the linked page.
struct MemoryPageView: View {
    @Bindable var model: MemoryModel
    let id: String
    @State private var showAllFacts = false
    @State private var confirmForget = false
    @State private var addingNote = false
    @State private var editing: RemoteMemoryFact?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openInboxItem) private var openInboxItem

    private static let collapsed = 5

    var body: some View {
        List {
            Group {
                if let message = model.errorMessage {
                    Label(message, systemImage: SharedSymbols.warning).foregroundStyle(.orange)
                }
                if let page = model.pages[id] { content(page) }
            }
            .listRowBackground(SharedTheme.card)
        }
        .navigationTitle(model.pages[id]?.title ?? "Memory")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .refreshable { await model.loadPage(id) }
        .task { await model.loadPage(id) }
        .onChange(of: model.forgottenPages) { _, gone in if gone.contains(id) { dismiss() } }
        .toolbar {
            Menu {
                Button { addingNote = true } label: { Label("Add note", systemImage: "plus") }
                    .accessibilityIdentifier("memory-page-add")
                Button(role: .destructive) { confirmForget = true } label: { Label("Forget page", systemImage: "trash") }
            } label: { Image(systemName: SharedSymbols.more) }
                .accessibilityIdentifier("memory-page-menu")
        }
        .sheet(isPresented: $addingNote) {
            MemoryNoteFormView(heading: "Add note", askTitle: false, text: "") { _, text in
                await model.addNote(text, page: id, title: "")
            }
        }
        .sheet(item: $editing) { fact in
            MemoryNoteFormView(heading: "Edit note", askTitle: false, text: fact.text) { _, text in
                await model.editFact(fact, to: text, on: id)
            }
        }
        .confirmationDialog("Forget \(model.pages[id]?.title ?? "this page")?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget page", role: .destructive) { Task { await model.forgetPage(id) } }
        } message: {
            Text("Forgets every fact on the page and its links. This cannot be undone.")
        }
    }

    @ViewBuilder private func content(_ page: RemoteMemoryPage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            MemoryTypeBadge(text: page.typeLabel)
            if !page.aliases.isEmpty { Text("Also known as \(page.aliases.joined(separator: ", "))").font(.subheadline) }
            ForEach(page.identifiers, id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(.secondary) }
            Text(meta(page)).font(.caption).foregroundStyle(.secondary)
            RecordIDLine(ref: page.id)
        }
        .accessibilityIdentifier("memory-header")
        Section("Facts \(page.facts.count)") {
            ForEach(showAllFacts ? page.facts : Array(page.facts.prefix(Self.collapsed))) { fact in
                VStack(alignment: .leading, spacing: 4) {
                    Text(fact.text)
                    Text(([fact.pinned ? "Pinned" : nil, fact.dateText.isEmpty ? nil : fact.dateText] + MemorySource.chips(fact.sources).map { Optional($0.label) })
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .listRowBackground(fact.pinned ? Color.accentColor.opacity(0.12) : SharedTheme.card)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("memory-fact-\(fact.id)")
                .swipeActions(edge: .leading) {
                    Button(fact.pinned ? "Unpin" : "Pin", systemImage: fact.pinned ? "pin.slash" : "pin") { Task { await model.pin(fact, on: id) } }
                        .tint(.accentColor)
                }
                .swipeActions(edge: .trailing) {
                    Button("Forget", role: .destructive) { Task { await model.forget(fact, on: id) } }
                    if model.canEdit {
                        Button("Edit", systemImage: "pencil") { editing = fact }.tint(.blue).accessibilityIdentifier("memory-fact-edit")
                    }
                }
                .contextMenu {
                    Button(fact.pinned ? "Unpin" : "Pin") { Task { await model.pin(fact, on: id) } }
                    if model.canEdit { Button("Edit", systemImage: "pencil") { editing = fact } }
                    Button("Forget fact", role: .destructive) { Task { await model.forget(fact, on: id) } }
                }
            }
            if page.facts.count > Self.collapsed {
                Button(showAllFacts ? "Show fewer facts" : "Show \(page.facts.count - Self.collapsed) more facts") { showAllFacts.toggle() }
                    .accessibilityIdentifier("memory-show-more")
            }
        }
        if !page.earlier.isEmpty {
            Section("Earlier \(page.earlier.count)") {
                DisclosureGroup("Replaced facts, newest first") {
                    ForEach(page.earlier) { fact in
                        Text(fact.text).strikethrough().foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("memory-earlier")
            }
        }
        if !page.inbox.isEmpty {
            Section("Inbox \(page.inbox.count)") {
                ForEach(page.inbox) { item in
                    Button { openInboxItem(item.id) } label: {
                        HStack {
                            Text(item.title).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityIdentifier("memory-inbox-\(item.id)")
                }
            }
        }
        ForEach(page.linkGroups) { group in
            Section(group.title) {
                ForEach(group.links) { link in
                    NavigationLink(value: MoreDestination.memoryPage(link.id)) {
                        HStack {
                            Image(systemName: MemoryType.symbol(link.type)).frame(width: 22)
                            Text(link.name)
                            MemoryTypeBadge(text: link.typeLabel)
                            Spacer()
                            Text("\(link.mentions)×").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("memory-link-\(link.id)")
                }
            }
        }
    }

    private func meta(_ page: RemoteMemoryPage) -> String {
        var parts = ["\(page.facts.count) fact\(page.facts.count == 1 ? "" : "s")"]
        let pinned = page.facts.filter(\.pinned).count
        if pinned > 0 { parts[0] += ", \(pinned) pinned" }
        if let updated = page.updated { parts.append("updated \(MemoryDay.label(updated).lowercased())") }
        return parts.joined(separator: " · ")
    }
}
