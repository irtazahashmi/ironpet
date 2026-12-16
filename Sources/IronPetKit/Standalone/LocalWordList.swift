import Foundation

/// The phone's word list as its agent's tools use it. Every read, write and log goes through `PhoneWordList`, the same code the editor
/// in Settings and the transcription paths use, so an agent's add and a user's edit cannot differ.
// @unchecked Sendable: the only state is the `PhoneWordList`, which is itself safe to share.
public final class LocalWordList: WordListHost, @unchecked Sendable {
    private let list: PhoneWordList

    public init(list: PhoneWordList) { self.list = list }
    public convenience init(database: StandaloneDatabase) { self.init(list: PhoneWordList(database: database)) }

    package func terms() async throws -> [WordTerm] { list.terms }

    /// Adds `term` with `heardAs`, or merges the form into the entry with the same spelling (ignoring case). The write is kept when the
    /// sealing key is not loaded yet, and logged later by `catchUp`.
    package func add(term: String, heardAs: String) async throws -> WordTerm {
        if let reason = list.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        guard let entry = list.added(term, misheard: [heardAs], source: .agent) else { throw AgentError("term is required") }
        return entry
    }

    /// Logs the terms the change log lacks. Run again once the sealing key is loaded.
    public func catchUp() { list.catchUp() }
}
