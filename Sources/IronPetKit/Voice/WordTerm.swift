import Foundation

/// A term the user wants dictation to spell correctly, with the ways it tends to come out wrong. One record per term, keyed by the
/// lower-cased term, kept in the database and synced to every paired device (`WordTerms`).
package struct WordTerm: Codable, Equatable, Identifiable {
    /// Who added the entry. An agent adds through the word list tools; every entry from Settings, the correction sheet or the old
    /// `word-list.json` is `hand`.
    package enum Source: String, Codable { case hand, agent }

    package init(term: String, misheard: [String] = [], source: Source = .hand, updated: Date = Date()) {
        self.term = term
        self.misheard = misheard
        self.source = source
        self.updated = updated
    }

    package var term: String
    /// Spellings the transcriber produces for this term, such as "length fuse" for "Langfuse".
    package var misheard: [String]
    package var source: Source
    /// When the entry last changed on the device that wrote it. The sync decides a conflict by the log's version, not by this.
    package var updated: Date

    package var id: String { term.lowercased() }

    /// Two entries are equal when they say the same thing. `updated` is left out, so a re-read entry equals the one that was written.
    package static func == (a: WordTerm, b: WordTerm) -> Bool {
        a.term == b.term && a.misheard == b.misheard && a.source == b.source
    }

    private enum CodingKeys: String, CodingKey { case term, misheard, source, updated }

    /// Reads the old `word-list.json` too, which has only `term` and `misheard`.
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        term = try c.decode(String.self, forKey: .term)
        misheard = try c.decodeIfPresent([String].self, forKey: .misheard) ?? []
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .hand
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? Date(timeIntervalSince1970: 0)
    }

    // MARK: Settings rows

    /// The label next to an entry an agent added. Nil for an entry added by hand.
    package var marker: String? { source == .agent ? "Added by an agent" : nil }
    /// An entry can be edited and deleted whoever added it.
    package var canEdit: Bool { true }
    package var canDelete: Bool { true }

    /// The footer under the Word list in Settings, Voice.
    package static let settingsFooter = "Names and terms that voice input should spell your way, such as a product or a teammate. Add how the recording usually gets it wrong, like \"length fuse\" for Langfuse. People, projects, organizations and tools that ironpet already remembers count without being added. The list syncs to your paired devices, sealed in the change log."
}
