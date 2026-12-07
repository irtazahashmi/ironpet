import IronPetCore
import IronPetKit
import SwiftUI

/// What the Inbox's form is doing: adding a task, or editing an open item.
enum InboxEditor: Equatable {
    case add
    case edit(String)
}

/// The form that adds an inbox task or edits an open one: title, description, due date and labels. Save is disabled while the title is
/// empty. The rules live in `InboxEditForm`.
struct InboxEditPage: View {
    let editor: InboxEditor
    @State var form: InboxEditForm
    /// Every label already on an item, for the suggestions under the label field.
    let usedLabels: [String]
    /// Returns a message when the store refuses the save, such as a title that is already in the inbox.
    let onSave: (InboxEditForm) -> String?
    let onCancel: () -> Void

    @State private var error: String?
    @FocusState private var titleFocused: Bool

    init(editor: InboxEditor, form: InboxEditForm, usedLabels: [String], onSave: @escaping (InboxEditForm) -> String?, onCancel: @escaping () -> Void) {
        self.editor = editor
        _form = State(initialValue: form)
        self.usedLabels = usedLabels
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var isAdd: Bool { editor == .add }

    var body: some View {
        ListDetailPage(section: "Inbox", onBack: onCancel) {
            Text(isAdd ? "Add task" : "Edit task").scaledFont(24, weight: .bold)
            CardSection(title: "Task") {
                VStack(alignment: .leading, spacing: 10) {
                    field("Title") {
                        TextField("What needs doing", text: $form.title)
                            .textFieldStyle(.roundedBorder)
                            .focused($titleFocused)
                            .onSubmit(save)
                            .accessibilityLabel("Title")
                        if !form.canSave {
                            Text("A title is required.").scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    field("Description") {
                        TextEditor(text: $form.notes)
                            .scaledFont(13)
                            .frame(minHeight: 90)
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
                            .accessibilityLabel("Description")
                    }
                    field("Due date") { dueRow }
                    field("Labels") { labelsRow }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error {
                Text(error).scaledFont(13).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(isAdd ? "Add task" : "Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.canSave)
            }
        }
        .onAppear { titleFocused = true }
    }

    private func save() {
        guard form.canSave else { return }
        form.addLabel()
        error = onSave(form)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).scaledFont(10, weight: .semibold).tracking(0.6).foregroundStyle(.tertiary)
            content()
        }
    }

    // MARK: Due date

    @ViewBuilder private var dueRow: some View {
        HStack(spacing: 8) {
            if let text = form.dueText {
                // A meeting's own words, such as "Friday". Choosing a date replaces them.
                Text("Due \(text)").scaledFont(13).foregroundStyle(.secondary)
                Button("Choose a date") { form.dueDate = Calendar.current.startOfDay(for: Date()) }
                Button("Clear") { form.due = nil }
            } else if form.dueDate != nil {
                DatePicker("Due date", selection: dueBinding, displayedComponents: .date)
                    .labelsHidden()
                    .datePickerStyle(.field)
                Button("Clear") { form.due = nil }.help("Remove the due date")
            } else {
                Text("None").scaledFont(13).foregroundStyle(.secondary)
                Button("Set a date") { form.dueDate = Calendar.current.startOfDay(for: Date()) }
                Button("Tomorrow") { form.dueDate = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) }
            }
        }
        .controlSize(.small)
    }

    private var dueBinding: Binding<Date> {
        Binding(get: { form.dueDate ?? Date() }, set: { form.dueDate = $0 })
    }

    // MARK: Labels

    @ViewBuilder private var labelsRow: some View {
        if !form.labels.isEmpty {
            FlowLayout(spacing: 6) {
                ForEach(form.labels, id: \.self) { label in
                    HStack(spacing: 4) {
                        Text(label)
                        Button { form.removeLabel(label) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove label \(label)")
                    }
                    .scaledFont(11.5, weight: .semibold)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
            }
        }
        HStack(spacing: 6) {
            TextField("Add a label", text: $form.typedLabel)
                .textFieldStyle(.roundedBorder)
                .onSubmit { form.addLabel() }
                .accessibilityLabel("New label")
            Button("Add") { form.addLabel() }
                .controlSize(.small)
                .disabled(form.typedLabel.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        let suggestions = Array(form.suggestions(used: usedLabels).prefix(8))
        if !suggestions.isEmpty {
            FlowLayout(spacing: 6) {
                ForEach(suggestions, id: \.self) { label in
                    Button { form.addLabel(label) } label: {
                        Text(label).scaledFont(11.5).padding(.horizontal, 9).padding(.vertical, 3)
                            .background(Capsule().strokeBorder(Color.primary.opacity(0.25)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Use label \(label)")
                }
            }
        }
    }
}
