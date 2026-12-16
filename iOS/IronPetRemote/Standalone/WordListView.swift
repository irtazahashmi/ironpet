import IronPetKit
import SwiftUI

/// Settings → Voice → Word list: the terms voice input spells your way, on this phone and on the paired Macs.
struct WordListView: View {
    let model: WordListModel
    /// Changes after each sync, so a term that arrived from a Mac shows without leaving the screen.
    let syncRevision: Int
    @State private var newTerm = ""
    @State private var newMisheard = ""

    var body: some View {
        List {
            Section {
                TextField("New term", text: $newTerm).onSubmit(add)
                    .accessibilityIdentifier("word-list-new-term")
                TextField("Often heard as (comma separated)", text: $newMisheard).onSubmit(add)
                    .accessibilityIdentifier("word-list-new-misheard")
                Button("Add", action: add)
                    .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("word-list-add")
            } footer: {
                Text(WordTerm.settingsFooter)
            }
            if !model.rows.isEmpty {
                Section("Terms") {
                    ForEach(model.rows) { row in
                        NavigationLink { WordTermEditor(model: model, row: row) } label: { label(row) }
                            .disabled(!row.canEdit)
                            .swipeActions {
                                if row.canDelete {
                                    Button("Delete", role: .destructive) { model.delete(id: row.id) }
                                        .accessibilityIdentifier("word-list-delete-\(row.id)")
                                }
                            }
                            .accessibilityIdentifier("word-list-row-\(row.id)")
                    }
                }
            }
        }
        .navigationTitle("Word list")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reload() }
        .onChange(of: syncRevision) { model.reload() }
        .accessibilityIdentifier("word-list")
    }

    private func label(_ row: WordListModel.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(row.term)
                if row.marker != nil {
                    Image(systemName: "sparkles").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            if let detail = row.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private func add() {
        guard model.add(term: newTerm, misheard: newMisheard) else { return }
        newTerm = ""
        newMisheard = ""
    }
}

/// One term, edited. Saving a spelling that another term has is refused and says so.
private struct WordTermEditor: View {
    let model: WordListModel
    let row: WordListModel.Row
    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var misheard: String
    @State private var refused = false

    init(model: WordListModel, row: WordListModel.Row) {
        self.model = model
        self.row = row
        _term = State(initialValue: row.term)
        _misheard = State(initialValue: row.misheard)
    }

    var body: some View {
        Form {
            Section {
                TextField("Term", text: $term).accessibilityIdentifier("word-list-edit-term")
                TextField("Often heard as (comma separated)", text: $misheard).accessibilityIdentifier("word-list-edit-misheard")
            } footer: {
                if refused {
                    Text("Another term has that spelling.").foregroundStyle(.red).accessibilityIdentifier("word-list-edit-refused")
                } else if let marker = row.marker {
                    Text(marker)
                }
            }
        }
        .navigationTitle(row.term)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("word-list-edit-save")
            }
        }
    }

    private func save() {
        if model.update(id: row.id, term: term, misheard: misheard) { dismiss() } else { refused = true }
    }
}
