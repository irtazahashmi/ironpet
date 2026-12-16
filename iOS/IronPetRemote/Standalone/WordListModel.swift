import IronPetKit
import Observation

/// The rows of Settings → Voice → Word list. The list itself is `PhoneWordList`, which syncs with the Macs. This computes what each row
/// shows and what it allows, and reads the list again after a sync or a change.
@MainActor @Observable
final class WordListModel {
    /// One term as the list shows it.
    struct Row: Identifiable, Equatable {
        let id: String
        let term: String
        /// The misheard forms as the editor shows them, comma separated.
        let misheard: String
        /// "Added by an agent" for a term an agent added, nil for one added by hand.
        let marker: String?
        let canEdit: Bool
        let canDelete: Bool

        init(_ entry: WordTerm) {
            id = entry.id
            term = entry.term
            misheard = entry.misheard.joined(separator: ", ")
            marker = entry.marker
            canEdit = entry.canEdit
            canDelete = entry.canDelete
        }

        /// One line under the term: how it is heard, then who added it.
        var detail: String? {
            let parts = [misheard.isEmpty ? nil : "Heard as \(misheard)", marker].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: ". ")
        }
    }

    @ObservationIgnored private let list: PhoneWordList
    private(set) var rows: [Row] = []

    init(list: PhoneWordList) {
        self.list = list
        reload()
    }

    /// Reads the list again, after a sync wrote to it.
    func reload() {
        rows = list.terms.map(Row.init)
    }

    /// Adds a term. Returns false for a blank term.
    @discardableResult
    func add(term: String, misheard: String) -> Bool {
        let added = list.add(term, misheard: Self.forms(misheard))
        reload()
        return added
    }

    /// Replaces the term `id` names. Returns false when the new spelling is blank or another term's.
    @discardableResult
    func update(id: String, term: String, misheard: String) -> Bool {
        guard rows.first(where: { $0.id == id })?.canEdit == true else { return false }
        let updated = list.update(id: id, term: term, misheard: Self.forms(misheard))
        reload()
        return updated
    }

    func delete(id: String) {
        guard rows.first(where: { $0.id == id })?.canDelete == true else { return }
        list.remove(id: id)
        reload()
    }

    /// "length fuse, lang few" as the two forms it names.
    static func forms(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
