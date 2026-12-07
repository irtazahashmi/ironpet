import IronPetKit
import SwiftUI

/// The form that adds an inbox item or edits an open one: title (required), description, due date and labels. The remote Inbox and the
/// standalone Inbox both open it, so the two phones behave the same. `save` returns nil when it worked and otherwise the sentence to show
/// under the fields, with the form still open.
struct InboxFormView: View {
    let heading: String
    let usedLabels: [String]
    let save: (InboxForm) async -> String?

    @State private var form: InboxForm
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(heading: String, form: InboxForm = InboxForm(), usedLabels: [String], save: @escaping (InboxForm) async -> String?) {
        self.heading = heading
        self.usedLabels = usedLabels
        self.save = save
        _form = State(initialValue: form)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $form.title).accessibilityIdentifier("inbox-form-title")
                    TextField("Description", text: $form.notes, axis: .vertical).lineLimit(3...8).accessibilityIdentifier("inbox-form-notes")
                }
                Section("Due date") { dueRows }
                Section("Labels") { labelRows }
                if let error {
                    Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("inbox-form-error") }
                }
            }
            .navigationTitle(heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("inbox-form-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await submit() } }
                        .disabled(!form.canSave || saving)
                        .accessibilityIdentifier("inbox-form-save")
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .accessibilityIdentifier("inbox-form")
    }

    private func submit() async {
        saving = true
        error = await save(form)
        saving = false
        if error == nil { dismiss() }
    }

    @ViewBuilder private var dueRows: some View {
        if let text = form.dueText {
            // Text an item arrived with, such as "Friday" from a meeting. It stays until the person picks a date or clears it.
            HStack {
                Text(text)
                Spacer()
                Button("Clear") { form.due = nil }.accessibilityIdentifier("inbox-form-due-clear")
            }
            Button("Pick a date") { form.dueDate = Date() }
        } else if form.dueDate != nil {
            DatePicker("Due", selection: Binding(get: { form.dueDate ?? Date() }, set: { form.dueDate = $0 }), displayedComponents: .date)
                .accessibilityIdentifier("inbox-form-due")
            Button("Clear due date", role: .destructive) { form.due = nil }.accessibilityIdentifier("inbox-form-due-clear")
        } else {
            Button("Add a due date") { form.dueDate = Date() }.accessibilityIdentifier("inbox-form-due-add")
        }
    }

    @ViewBuilder private var labelRows: some View {
        ForEach(form.labels, id: \.self) { label in
            HStack {
                Label(label, systemImage: "tag")
                Spacer()
                Button { form.removeLabel(label) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove label \(label)")
            }
        }
        HStack {
            TextField("Add a label", text: $form.typedLabel)
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .onSubmit { form.addLabel() }
                .accessibilityIdentifier("inbox-form-label")
            Button("Add") { form.addLabel() }
                .disabled(form.typedLabel.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("inbox-form-label-add")
        }
        ForEach(form.suggestions(used: usedLabels).prefix(8), id: \.self) { label in
            Button { form.addLabel(label) } label: { Label(label, systemImage: "plus.circle").foregroundStyle(.secondary) }
                .accessibilityIdentifier("inbox-form-suggest-\(label)")
        }
    }
}

/// A row of chips that filters the Inbox by one label. It shows nothing while no item has a label.
struct LabelFilterBar: View {
    let labels: [String]
    @Binding var selection: String?

    var body: some View {
        if !labels.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("All", selected: selection == nil) { selection = nil }.accessibilityIdentifier("inbox-filter-all")
                    ForEach(labels, id: \.self) { label in
                        chip(label, selected: selection.map { InboxLabels.contains([label], $0) } ?? false) { selection = label }
                            .accessibilityIdentifier("inbox-filter-\(label)")
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inbox-filter")
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
