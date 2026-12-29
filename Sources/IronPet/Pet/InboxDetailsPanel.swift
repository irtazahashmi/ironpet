import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// The panel beside the Inbox list for one item. The title and the description change in place and save on Return or when the field
/// loses focus. Below them are the due date, the labels, the source, the full Sources list, Automate this, the history and Remove.
struct InboxDetailsPanel: View {
    let item: TaskSuggestion
    let ticked: Bool
    let mode: InboxGroupingMode
    let state: InboxState
    let tasks: TasksAPI
    var review: ReviewAPI?
    let onClose: () -> Void
    let onToggle: () -> Void
    let onRemove: () -> Void
    let onOpenURL: (URL) -> Void
    let onOpenChat: (String) -> Void
    let onOpenMeeting: (String) -> Void

    private enum Field { case title, notes }

    @State private var title: String
    @State private var notes: String
    @State private var pickingDate = false
    @State private var addingLabel = false
    @State private var typedLabel = ""
    @FocusState private var focus: Field?

    init(item: TaskSuggestion, ticked: Bool, mode: InboxGroupingMode, state: InboxState, tasks: TasksAPI, review: ReviewAPI?, onClose: @escaping () -> Void,
         onToggle: @escaping () -> Void, onRemove: @escaping () -> Void, onOpenURL: @escaping (URL) -> Void, onOpenChat: @escaping (String) -> Void,
         onOpenMeeting: @escaping (String) -> Void) {
        self.item = item; self.ticked = ticked; self.mode = mode; self.state = state; self.tasks = tasks; self.review = review
        self.onClose = onClose; self.onToggle = onToggle; self.onRemove = onRemove; self.onOpenURL = onOpenURL
        self.onOpenChat = onOpenChat; self.onOpenMeeting = onOpenMeeting
        _title = State(initialValue: item.title)
        _notes = State(initialValue: item.notes)
    }

    private var model: InboxRowModel { InboxRowModel(item: item, ticked: ticked, mode: mode) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    top
                    HStack(alignment: .top, spacing: 10) {
                        InboxCheckbox(model: model, size: 22, action: onToggle).padding(.top, 1)
                        TextField("Title", text: $title, axis: .vertical)
                            .textFieldStyle(.plain)
                            .scaledFont(17, weight: .semibold)
                            .lineLimit(1...5)
                            .strikethrough(ticked)
                            .focused($focus, equals: .title)
                            .onSubmit(saveText)
                            .disabled(ticked)
                            .accessibilityLabel("Title")
                            .accessibilityIdentifier("inbox-details-title")
                    }
                    TextEditor(text: $notes)
                        .scrollContentBackground(.hidden)
                        .scaledFont(13.5)
                        .frame(minHeight: 44, maxHeight: 180)
                        .padding(.horizontal, -5)
                        .focused($focus, equals: .notes)
                        .disabled(ticked)
                        .overlay(alignment: .topLeading) {
                            if notes.isEmpty {
                                Text("Add a description").scaledFont(13.5).foregroundStyle(.tertiary).allowsHitTesting(false).padding(.top, 0)
                            }
                        }
                        .accessibilityLabel("Description")
                    card
                    if let onAutomate = automation {
                        Button("Automate this", action: onAutomate)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("Open a chat that proposes an automation or skill for this routine. Nothing is created until you agree.")
                    }
                    InboxSourcesSection(rows: item.sourceRows, onOpenURL: onOpenURL, onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
                    history
                    if let message = state.error {
                        Text(message).scaledFont(12).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 14)
            }
            Divider().opacity(0.4)
            Button(action: onRemove) {
                Label("Remove from Inbox", systemImage: "trash").scaledFont(13.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .disabled(ticked)
            .help("Take this item off the list")
            .accessibilityIdentifier("inbox-details-remove")
        }
        .onChange(of: focus) { old, new in if old != nil, new == nil || new != old { saveText() } }
        // Closing the panel or opening another row rebuilds it before focus changes, so keep a half-typed edit.
        .onDisappear { saveText() }
    }

    /// The origin line with the age, and the close button.
    private var top: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            InboxOriginText(line: item.originLine, time: InboxRowText.relativeTime(item.created, Date()), onOpenChat: onOpenChat)
                .scaledFont(12)
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close the details")
            .accessibilityLabel("Close details")
        }
    }

    // MARK: Card

    private var card: some View {
        VStack(spacing: 0) {
            cardRow(symbol: "calendar", title: "Due") {
                Menu {
                    InboxDateMenuItems(state: state, hasDue: item.due != nil, onSet: { state.setDue(item, $0) }, onPick: { pickingDate = true })
                } label: {
                    Text(model.due.text ?? "No due date").foregroundStyle(model.due.overdue ? Color.red : Color.primary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(ticked)
                .accessibilityLabel("Due")
                .accessibilityValue(model.due.text ?? "none")
                .popover(isPresented: $pickingDate, arrowEdge: .leading) {
                    InboxDatePopover(start: InboxEditForm(item: item).dueDate) { state.setDue(item, dayText($0)); pickingDate = false }
                }
            }
            Divider().opacity(0.4)
            cardRow(symbol: "tag", title: "Labels") {
                HStack(spacing: 4) {
                    ForEach(item.labels, id: \.self) { label in
                        Button { state.setLabels(item, item.labels.filter { !InboxLabels.contains([$0], label) }) } label: {
                            Chip(text: label, tint: .accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Remove the label \(label)")
                        .accessibilityLabel("Remove label \(label)")
                    }
                    Button(item.labels.isEmpty ? "Add a label" : "Add") { addingLabel = true }
                        .buttonStyle(.link)
                        .disabled(ticked)
                        .popover(isPresented: $addingLabel, arrowEdge: .leading) { labelPopover }
                }
            }
            if let url = item.openURL {
                Divider().opacity(0.4)
                cardRow(symbol: "arrow.up.right", title: "Source") {
                    Button("Open source") { onOpenURL(url) }.buttonStyle(.link).help("Open \(url.host ?? "the link")")
                }
            }
        }
        .cardMaterial()
    }

    private func cardRow<Trailing: View>(symbol: String, title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).scaledFont(13).foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
            Text(title).scaledFont(13.5).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            trailing().scaledFont(13.5).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
    }

    private var labelPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Add a label", text: $typedLabel)
                .textFieldStyle(.roundedBorder)
                .onSubmit { addLabel(typedLabel) }
                .accessibilityLabel("New label")
            let suggestions = InboxLabels.suggestions(typed: typedLabel, used: TaskSuggestion.labelsInUse(tasks.suggestions), chosen: item.labels)
            if !suggestions.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(Array(suggestions.prefix(8)), id: \.self) { label in
                        Button { addLabel(label) } label: {
                            Text(label).scaledFont(11.5).padding(.horizontal, 9).padding(.vertical, 3)
                                .background(Capsule().strokeBorder(Color.primary.opacity(0.25)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Use label \(label)")
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 240)
    }

    private func addLabel(_ text: String) {
        var form = InboxEditForm(item: item)
        form.addLabel(text)
        typedLabel = ""
        addingLabel = false
        state.setLabels(item, form.labels)
    }

    // MARK: History

    @ViewBuilder private var history: some View {
        let notes = tasks.notes(for: item.id)
        if !notes.isEmpty {
            CardSection(title: "History") {
                ForEach(Array(notes.enumerated()), id: \.offset) { index, note in
                    if index > 0 { Divider() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.text).scaledFont(12.5).textSelection(.enabled)
                        Text("\(note.by == "user" ? "You" : note.by), \(InboxTime.arrived(note.at))").scaledFont(11).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: Saving

    private func saveText() {
        guard !ticked else { return }
        if !state.save(item, title: title, notes: notes) {
            // A blank title or a refused save puts the stored text back.
            if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { title = item.title }
        }
    }

    private func dayText(_ date: Date) -> String {
        var form = InboxEditForm()
        form.dueDate = Calendar.current.startOfDay(for: date)
        return form.due ?? ""
    }

    private var automation: (() -> Void)? {
        guard !ticked, let review, review.isReviewSuggestion(item) else { return nil }
        return { _ = review.automate(item.id) }
    }
}

/// The panel of an item resolved today: who resolved it and why, and where it came from.
struct InboxResolvedPanel: View {
    let record: ResolvedSuggestion
    let onClose: () -> Void
    let onOpenURL: (URL) -> Void
    let onOpenChat: (String) -> Void
    let onOpenMeeting: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close the details")
                    .accessibilityLabel("Close details")
                }
                InboxResolvedHeader(record: record, onOpenChat: onOpenChat)
                CardSection(title: "Evidence") {
                    Text(record.reason).scaledFont(13).textSelection(.enabled).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
                InboxSourcesSection(rows: record.sourceRows, onOpenURL: onOpenURL, onOpenChat: onOpenChat, onOpenMeeting: onOpenMeeting)
            }
            .padding(14)
        }
    }
}
