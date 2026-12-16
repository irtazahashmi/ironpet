import Foundation
import IronPetKit

/// The word list tools agents see at `POST /mcp`: `word_list_add(term, heard_as)` and `word_list_list`. They work on `WordListStore`,
/// which logs each change for sync. The phone's agent has the same two tools over its own list (`WordListTools`).
@MainActor
package enum WordListMCP {
    package nonisolated static var tools: [[String: Any]] {
        [
            ["name": WordListAgent.addTool,
             "description": WordListAgent.addDetail + " The entry's source is \"agent\", and the user can edit or delete it in Settings, Voice.",
             "inputSchema": ["type": "object",
                             "properties": ["term": ["type": "string", "description": "The right spelling, such as \"IronPet\""],
                                            "heard_as": ["type": "string", "description": "What the transcript said instead, such as \"iron pad\""]],
                             "required": ["term", "heard_as"]]],
            ["name": WordListAgent.listTool,
             "description": WordListAgent.listDetail,
             "inputSchema": ["type": "object", "properties": [String: Any]()]],
        ]
    }

    package nonisolated static let names: Set<String> = WordListAgent.toolNames

    package struct Failure: Error { let message: String }

    package static func call(_ name: String, _ arguments: [String: Any], list: WordListStore) -> Result<Any, Failure> {
        switch name {
        case WordListAgent.addTool:
            func text(_ key: String) -> String? {
                (arguments[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            guard let term = text("term") else { return .failure(Failure(message: "term is required")) }
            guard let heard = text("heard_as") else { return .failure(Failure(message: "heard_as is required")) }
            list.add(term, misheard: [heard], source: .agent)
            guard let entry = list.terms.first(where: { $0.id == term.lowercased() }) else {
                return .failure(Failure(message: "the word list could not be saved"))
            }
            return .success(json(entry))
        case WordListAgent.listTool:
            return .success(["words": list.terms.map(json)])
        default:
            return .failure(Failure(message: "unknown tool \(name)"))
        }
    }

    private static func json(_ term: WordTerm) -> [String: Any] {
        ["term": term.term, "misheard": term.misheard, "source": term.source.rawValue]
    }
}
