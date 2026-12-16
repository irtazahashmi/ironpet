import Foundation

/// What agents are told about the word list, and how a spoken message is marked. Shared by the Mac's chat and the phone's agent, so
/// both say the same words.
public enum WordListAgent {
    /// The tools an agent has for the list: `word_list_add(term, heard_as)` and `word_list_list`.
    public static let addTool = "word_list_add"
    public static let listTool = "word_list_list"
    public static let toolNames: Set<String> = [addTool, listTool]

    /// The line a message that was dictated or said in voice mode carries after its text. A typed message has none.
    public static let spokenMarker = "[spoken message]"

    /// The instruction in the first turn of a Mac chat session and in the phone agent's system prompt. Jobs and automations do not get it.
    public static let instructions = """
        When a spoken message contains a word that was clearly transcribed wrong, and you understood what was meant (for example 'iron pad' for 'IronPet', 'length views' for 'Langfuse'), call `word_list_add` with the right term and the misheard form. Only for names and specific terms, not for ordinary words or grammar. Don't mention it unless asked. A spoken message carries the line \(spokenMarker).
        """

    /// `text` with the spoken marker on its own last line when `spoken` is true, otherwise `text` as it is.
    public static func marked(_ text: String, spoken: Bool) -> String {
        spoken ? text + "\n\n" + spokenMarker : text
    }

    /// What `word_list_add` answers: the entry as it is after the call.
    package static func describe(_ term: WordTerm) -> String {
        term.misheard.isEmpty ? term.term : "\(term.term) (misheard as: \(term.misheard.joined(separator: ", ")))"
    }

    /// The text of the tool descriptions, one place for the Mac's MCP tools and the phone's.
    public static let addDetail = "Add a name or specific term to the user's word list, which voice input uses to spell it right, with the way it was misheard. If the term is in the list already (ignoring case), the misheard form is added to that entry. Use it only for names and specific terms, never for ordinary words."
    public static let listDetail = "List the user's word list: every term with its misheard forms."
}

extension WordTerm {
    /// The entry that results from adding `term` with `forms` to `existing`, the entry with the same spelling ignoring case, or to nothing.
    /// An existing entry keeps its source, and its spelling when an agent adds, and gains each form it lacks (ignoring case). Nil when `term` is empty.
    package static func merged(_ existing: WordTerm?, term: String, forms: [String], source: Source, now: Date = Date()) -> WordTerm? {
        let spelled = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelled.isEmpty else { return nil }
        let cleaned = cleanedForms(forms, excluding: spelled)
        var entry: WordTerm
        if var existing {
            // The user's spelling of an entry is theirs: an agent that writes it in another case does not change it.
            if source == .hand { existing.term = spelled }
            for form in cleaned where !existing.misheard.contains(where: { $0.caseInsensitiveCompare(form) == .orderedSame }) {
                existing.misheard.append(form)
            }
            entry = existing
        } else {
            entry = WordTerm(term: spelled, misheard: cleaned, source: source)
        }
        entry.updated = now
        return entry
    }

    /// `forms` trimmed, without empty ones, duplicates (ignoring case) and the term itself.
    package static func cleanedForms(_ forms: [String], excluding term: String) -> [String] {
        var seen: Set<String> = [term.lowercased()]
        var result: [String] = []
        for form in forms {
            let trimmed = form.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted { result.append(trimmed) }
        }
        return result
    }
}
