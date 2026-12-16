import Foundation

/// The word list on the phone: the `word_terms` table of the phone's database, which sync keeps equal to the Macs' lists
/// (`WordTerms`). The Word list in Settings edits it, and dictation, voice mode and meetings read it (`SpokenVocabulary`).
///
/// Nothing is cached. `terms` reads the table, so a term that synced in shows at once. A change is written to the table and logged in the
/// same transaction as a Mac does it. While the voice store key is not loaded the log cannot seal the term, so the term stays in the
/// table and `catchUp` logs it later.
public final class PhoneWordList: @unchecked Sendable { // @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
    private let database: Database

    public init(database: StandaloneDatabase) {
        self.database = database.database
        catchUp()
    }

    /// The terms, oldest change first.
    public var terms: [WordTerm] { (try? database.read { try WordTerms.all($0) }) ?? [] }

    /// Adds a term, or merges the misheard forms into the entry with the same spelling (ignoring case). Returns false for a blank term or a write the database refused.
    @discardableResult
    public func add(_ term: String, misheard: [String] = [], source: WordTerm.Source = .hand) -> Bool {
        added(term, misheard: misheard, source: source) != nil
    }

    /// `add`, returning the entry it wrote, or nil for a blank term or a refused write. The agent's tools use it.
    package func added(_ term: String, misheard: [String], source: WordTerm.Source) -> WordTerm? {
        guard let entry = WordTerms.adding(term, misheard: misheard, source: source, to: terms) else { return nil }
        return write { try WordTerms.put($0, entry) } ? entry : nil
    }

    /// Why the database cannot be used, or nil.
    package var unavailableReason: String? { database.unavailableReason }

    /// Replaces the entry `id` names. Returns false, and changes nothing, for a blank term or a spelling another entry has.
    @discardableResult
    public func update(id: String, term: String, misheard: [String]) -> Bool {
        guard let entry = WordTerms.editing(id: id, term: term, misheard: misheard, in: terms) else { return false }
        return write { try WordTerms.replace($0, id: id, with: entry) }
    }

    @discardableResult
    public func remove(id: String) -> Bool {
        write { try WordTerms.delete($0, id) }
    }

    /// Logs the terms the change log lacks, once the voice store key is loaded.
    public func catchUp() {
        _ = try? database.write { try WordTerms.catchUp($0) }
    }

    /// Writes the table, then logs it. Logging a term needs the voice store key, so it is a second step that can fail alone: the term
    /// is in the table already, and the next `catchUp` logs it. A delete is logged in the first step, since it carries no value to seal.
    private func write(_ change: (Database.Connection) throws -> Void) -> Bool {
        do { try database.write { try change($0) } } catch { return false }
        catchUp()
        return true
    }
}
