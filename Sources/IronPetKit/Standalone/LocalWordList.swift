import Foundation

/// The phone's word list: the `word_terms` table of `StandaloneDatabase`, logged for sync as on the Mac. The agent's tools read and write it,
/// and the change log carries it to the paired Macs.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalWordList: WordListHost, @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    package func terms() async throws -> [WordTerm] { try database.read { try WordTerms.all($0) } }

    /// Adds `term` with `heardAs`, or merges the form into the entry with the same spelling (ignoring case). The write is kept when the
    /// sealing key is not loaded yet, and logged later by `catchUp`.
    package func add(term: String, heardAs: String) async throws -> WordTerm {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        let id = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let entry: WordTerm? = try database.read { db in
            WordTerm.merged(try WordTerms.all(db).first { $0.id == id }, term: term, forms: [heardAs], source: .agent)
        }
        guard let entry else { throw AgentError("term is required") }
        try database.write { try WordTerms.put($0, entry) }
        catchUp()
        return entry
    }

    /// Logs the terms the change log lacks. Run again once the sealing key is loaded.
    public func catchUp() {
        try? database.write { try WordTerms.catchUp($0) }
    }
}
