import Foundation

/// The edits of the word list, shared by the Mac's `WordListStore` and the phone's `PhoneWordList` so both spell a change the same way.
/// Each function returns the entry to write and touches no database. `WordTerms.replace` and `WordTerms.delete` do that.
extension WordTerms {
    /// The misheard forms trimmed, without blanks, repeats or the term itself.
    package static func cleaned(_ forms: [String], excluding term: String) -> [String] {
        var seen: Set<String> = [term.lowercased()]
        var result: [String] = []
        for form in forms {
            let trimmed = form.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted { result.append(trimmed) }
        }
        return result
    }

    /// The entry an add writes: the term with its forms, or the entry of `terms` that has the same spelling (ignoring case) with the forms
    /// merged in. That entry keeps its source. Nil for a blank term.
    package static func adding(_ term: String, misheard: [String], source: WordTerm.Source, to terms: [WordTerm], now: Date = Date()) -> WordTerm? {
        let spelled = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelled.isEmpty else { return nil }
        let forms = cleaned(misheard, excluding: spelled)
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
        entry.updated = now
        return entry
    }

    /// The entry an edit of `id` writes. Nil when the term is blank, `id` is not in `terms`, or the new spelling is another entry's.
    /// The entry keeps its source.
    package static func editing(id: String, term: String, misheard: [String], in terms: [WordTerm], now: Date = Date()) -> WordTerm? {
        let spelled = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelled.isEmpty, let existing = terms.first(where: { $0.id == id }) else { return nil }
        if spelled.lowercased() != id, terms.contains(where: { $0.id == spelled.lowercased() }) { return nil }
        return WordTerm(term: spelled, misheard: cleaned(misheard, excluding: spelled), source: existing.source, updated: now)
    }

    /// Writes `entry` in place of the entry `id` names, in one transaction. A rename removes the old term and logs its delete, so a
    /// failure cannot lose the term. Call it inside a `Database.write`.
    package static func replace(_ db: Database.Connection, id: String, with entry: WordTerm) throws {
        if entry.id != id {
            try remove(db, id)
            try logDelete(db, id)
        }
        try put(db, entry)
    }

    /// Removes the term and logs the delete. Call it inside a `Database.write`.
    package static func delete(_ db: Database.Connection, _ id: String) throws {
        try remove(db, id)
        try logDelete(db, id)
    }
}
