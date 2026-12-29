import IronPetCore
import IronPetKit
import SwiftUI

/// The short form the "Add a task" line opens into: a title, notes, the day chips, Label, Cancel and Add task. Return in the title adds
/// the task and Escape cancels. Add task is disabled while the title is blank. The rules live in `InboxEditForm`.
struct InboxQuickAddView: View {
    @Binding var quick: InboxQuickAdd
    /// Every label already on an item, offered in the Label popover.
    let usedLabels: [String]
    /// A message when the store refused the add, such as a title that is already in the inbox.
    var error: String?
    let onAdd: () -> Void
    let onCancel: () -> Void

    private enum Field { case title, notes }

    @FocusState private var focus: Field?
    @State private var pickingDate = false
    @State private var pickingLabel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $quick.form.title)
                .textFieldStyle(.plain)
                .scaledFont(14)
                .focused($focus, equals: .title)
                .onSubmit { onAdd() }
                .accessibilityLabel("Title")
                .accessibilityIdentifier("inbox-add-title")
            TextField("Notes", text: $quick.form.notes, axis: .vertical)
                .textFieldStyle(.plain)
                .scaledFont(13)
                .foregroundStyle(.secondary)
                .lineLimit(1...4)
                .focused($focus, equals: .notes)
                .accessibilityLabel("Notes")
            HStack(alignment: .top, spacing: 12) {
            FlowLayout(spacing: 8) {
                chip("Today", on: quick.day == .today) { quick.choose(.today) }
                chip("Tomorrow", on: quick.day == .tomorrow) { quick.choose(.tomorrow) }
                chip(pickedTitle, on: quick.day == .picked) {
                    if quick.day == .picked { quick.clearDay() } else { pickingDate = true }
                }
                    .popover(isPresented: $pickingDate) {
                        InboxDatePopover(start: quick.form.dueDate) { quick.pick($0); pickingDate = false }
                    }
                chip("Label", on: false) { pickingLabel = true }
                    .popover(isPresented: $pickingLabel) { labelPopover }
                ForEach(quick.form.labels, id: \.self) { label in
                    Button { quick.form.removeLabel(label) } label: {
                        HStack(spacing: 4) {
                            Text(label)
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        }
                        .scaledFont(12, weight: .semibold)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove label \(label)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Button("Cancel", action: onCancel).buttonStyle(.plain).keyboardShortcut(.cancelAction).scaledFont(13)
                Button("Add task", action: onAdd)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!quick.canSave)
                    .accessibilityIdentifier("inbox-add-submit")
            }
            .fixedSize()
            }
            if let error {
                Text(error).scaledFont(12).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14)))
        .onAppear { focus = .title }
    }

    private var pickedTitle: String {
        guard quick.day == .picked, let date = quick.form.dueDate else { return "Pick a date" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .scaledFont(13)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: on ? 1.5 : 0))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var labelPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Add a label", text: $quick.form.typedLabel)
                .textFieldStyle(.roundedBorder)
                .onSubmit { quick.form.addLabel() }
                .accessibilityLabel("New label")
            let suggestions = Array(quick.form.suggestions(used: usedLabels).prefix(8))
            if !suggestions.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(suggestions, id: \.self) { label in
                        Button { quick.form.addLabel(label) } label: {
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
}
