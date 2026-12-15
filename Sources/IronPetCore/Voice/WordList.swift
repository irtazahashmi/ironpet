import Foundation
import IronPetKit

/// The user's personal word list. It lives in the database as `word_terms` rows and syncs to every paired device through the change
/// log (`WordTerms`, `SyncWordList.swift`), where each term is logged only sealed. Before the list synced, it was one JSON file,
/// `~/.ironpet/word-list.json`. The first start with a database reads that file into the table with source "hand" and renames it to
/// `word-list.json.imported`, so a second start does not read it again.
@MainActor
package final class WordListStore: ObservableObject {
    package nonisolated static var defaultURL: URL { Paths.root.appendingPathComponent("word-list.json") }
    /// The suffix the old file gets once its terms are in the database.
    package nonisolated static let importedSuffix = ".imported"

    @Published package private(set) var terms: [WordTerm] = []
    private let database: Database

    /// `database` holds the list. `legacyURL` is the old JSON file to import, once. Without a database the list is in memory only.
    package init(database: Database? = nil, legacyURL: URL? = nil) {
        self.database = database ?? Database.open(path: nil, migrations: AppMigrations.all).database
        if let legacyURL { importLegacy(legacyURL) }
        reload()
        catchUp()
    }

    /// Reads the table again, after a sync wrote to it. The table has no row for a deleted term.
    package func reload() {
        terms = (try? database.read { try WordTerms.all($0) }) ?? []
    }

    /// Logs the terms the change log lacks, once the sealing key is loaded. A term that cannot be sealed yet stays in the table.
    package func catchUp() {
        do { try database.write { try WordTerms.catchUp($0) } } catch {
            VoiceTiming.log.notice("The word list is not logged for sync yet: \(error.localizedDescription)")
        }
    }

    /// Adds a term, or merges the misheard forms into the entry that already has the same spelling (ignoring case). The entry that
    /// exists keeps its source.
    package func add(_ term: String, misheard: [String] = [], source: WordTerm.Source = .hand) {
        let spelled = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelled.isEmpty else { return }
        let forms = Self.cleaned(misheard, excluding: spelled)
        var entry: WordTerm
        if let existing = terms.first(where: { $0.id == spelled.lowercased() }) {
            entry = existing
            entry.term = spelled
            for form in forms where !entry.misheard.contains(where: { $0.caseInsensitiveCompare(form) == .orderedSame }) {
                entry.misheard.append(form)
            }
        } else {
            entry = WordTerm(term: spelled, misheard: forms, source: source)
        }
        entry.updated = Date()
        save(entry)
    }

    /// Replaces the entry `id` names. Renaming onto another entry's spelling is refused. The entry keeps its source.
    @discardableResult
    package func update(id: String, term: String, misheard: [String]) -> Bool {
        let spelled = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelled.isEmpty, let existing = terms.first(where: { $0.id == id }) else { return false }
        if spelled.lowercased() != id, terms.contains(where: { $0.id == spelled.lowercased() }) { return false }
        let entry = WordTerm(term: spelled, misheard: Self.cleaned(misheard, excluding: spelled), source: existing.source)
        do {
            // A rename removes the old term and writes the new one in one transaction, so a failure cannot lose the term.
            try database.write {
                if entry.id != id {
                    try WordTerms.remove($0, id)
                    try WordTerms.logDelete($0, id)
                }
                try WordTerms.put($0, entry)
            }
        } catch {
            VoiceTiming.log.notice("Could not save the word list: \(error.localizedDescription)")
        }
        reload()
        catchUp()
        return true
    }

    package func remove(id: String) {
        delete(id)
        reload()
    }

    private func save(_ entry: WordTerm) {
        do { try database.write { try WordTerms.put($0, entry) } } catch {
            VoiceTiming.log.notice("Could not save the word list: \(error.localizedDescription)")
        }
        reload()
        catchUp()
    }

    private func delete(_ id: String) {
        do {
            try database.write {
                try WordTerms.remove($0, id)
                try WordTerms.logDelete($0, id)
            }
        } catch {
            VoiceTiming.log.notice("Could not delete from the word list: \(error.localizedDescription)")
        }
    }

    // MARK: Old file

    private func importLegacy(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let decoded = try? JSONDecoder().decode([WordTerm].self, from: data) else {
            VoiceTiming.log.notice("The old word list file could not be read, so it was left where it is.")
            return
        }
        do {
            try database.write { db in
                let have = Set(try WordTerms.all(db).map(\.id))
                for var term in decoded where !term.term.isEmpty && !have.contains(term.id) {
                    // A peer may have deleted the term after the file was written, and the import must not bring it back.
                    if try WordTerms.isDeleted(db, term.id) { continue }
                    term.source = .hand
                    term.updated = Date()
                    try WordTerms.put(db, term)
                }
            }
            try FileManager.default.moveItem(at: url, to: url.appendingPathExtension(String(Self.importedSuffix.dropFirst())))
        } catch {
            VoiceTiming.log.notice("Could not move the old word list into the database: \(error.localizedDescription)")
        }
    }

    private static func cleaned(_ forms: [String], excluding term: String) -> [String] {
        var seen: Set<String> = [term.lowercased()]
        var result: [String] = []
        for form in forms {
            let trimmed = form.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted { result.append(trimmed) }
        }
        return result
    }
}
