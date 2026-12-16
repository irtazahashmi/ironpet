import Foundation

/// The phone's word list as its agent's tools read it. `LocalWordList` implements it over the phone's database.
package protocol WordListHost: Sendable {
    func terms() async throws -> [WordTerm]
    /// Adds `term` with the form it was misheard as, or merges the form into the entry with the same spelling (ignoring case).
    func add(term: String, heardAs: String) async throws -> WordTerm
}

/// `word_list_add` and `word_list_list`: the tools the Mac's agents have, on the phone. They write the phone's own list, which reaches
/// the Macs through sync.
public enum WordListTools {
    public static func all(_ list: LocalWordList) -> [any AgentTool] { all(list as any WordListHost) }

    package static func all(_ host: any WordListHost) -> [any AgentTool] { [Add(host: host), List(host: host)] }

    struct Add: AgentTool {
        let host: any WordListHost
        var name: String { WordListAgent.addTool }
        var detail: String { WordListAgent.addDetail }
        var schema: [String: AgentJSON] {
            Self.objectSchema(["term": Self.property("string", "The right spelling, such as \"IronPet\""),
                               "heard_as": Self.property("string", "What the transcript said instead, such as \"iron pad\"")], required: ["term", "heard_as"])
        }
        func run(_ arguments: [String: Any]) async throws -> String {
            let term = try AgentArguments.required(arguments, "term")
            let heard = try AgentArguments.required(arguments, "heard_as")
            return "Word list: " + WordListAgent.describe(try await host.add(term: term, heardAs: heard))
        }
    }

    struct List: AgentTool {
        let host: any WordListHost
        var name: String { WordListAgent.listTool }
        var detail: String { WordListAgent.listDetail }
        var schema: [String: AgentJSON] { Self.objectSchema([:]) }
        func run(_ arguments: [String: Any]) async throws -> String {
            let terms = try await host.terms()
            return terms.isEmpty ? "The word list is empty." : terms.map { "- " + WordListAgent.describe($0) }.joined(separator: "\n")
        }
    }
}
