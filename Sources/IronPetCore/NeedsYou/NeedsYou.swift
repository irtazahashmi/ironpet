import Foundation

/// One thing that waits for the user right now. Built on the fly from live state and never stored.
package struct NeedsYouEntry: Equatable, Identifiable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// A Herdr terminal labelled `hr.status=needs-you`. `address` is the terminal's address, such as `t17y`.
        case terminal(address: String)
        /// A watched agent session stopped at a question or a permission prompt. `sessionID` is the `AgentSession` id.
        case agentPrompt(sessionID: String)
        /// An open pull request of the user that is green and mergeable.
        case pullRequestToMerge
        /// An open pull request that asks the user for a review.
        case pullRequestToReview
    }

    package var id: String
    package var kind: Kind
    package var title: String
    package var detail: String
    /// The pull request page. Nil for terminals and sessions.
    package var url: URL?

    package init(id: String, kind: Kind, title: String, detail: String, url: URL? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.url = url
    }
}

/// Reads the live state behind the Needs you list: Herdr terminals through `hc`, pull requests through `gh`, and the agent sessions
/// ironpet already watches. A missing or failing command gives an empty list, never an error.
package struct NeedsYouProvider: Sendable {
    package var spawner: ProcessSpawner
    package var timeout: TimeInterval
    package var environment: @Sendable () -> [String: String]

    package init(spawner: ProcessSpawner, timeout: TimeInterval = 20,
                 environment: @escaping @Sendable () -> [String: String] = { CommandRunner.defaultEnvironment() }) {
        self.spawner = spawner
        self.timeout = timeout
        self.environment = environment
    }

    package static let terminalLabel = "hr.status=needs-you"

    /// The GraphQL query for both pull request lists in one `gh` call.
    package static let pullRequestQuery = """
    fragment pr on PullRequest {
      number title url isDraft mergeable reviewDecision autoMergeRequest { enabledAt }
      repository { nameWithOwner }
      commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
    }
    query {
      mine: search(query: "is:pr is:open author:@me archived:false", type: ISSUE, first: 30) { nodes { ...pr } }
      requested: search(query: "is:pr is:open review-requested:@me archived:false draft:false", type: ISSUE, first: 30) { nodes { ...pr } }
    }
    """

    // MARK: Running

    /// The Herdr terminals that wait for the user.
    package func terminals() async -> [NeedsYouEntry] {
        let result = await CommandRunner.run(executable: "/usr/bin/env", arguments: ["hc", "ls", "--label", Self.terminalLabel, "--json"],
                                             spawner: spawner, timeout: timeout, environment: environment())
        guard result.ok else { return [] }
        return Self.parseTerminals(result.stdout)
    }

    /// The user's green pull requests and the ones that wait for their review.
    package func pullRequests() async -> [NeedsYouEntry] {
        let result = await CommandRunner.run(executable: "/usr/bin/env", arguments: ["gh", "api", "graphql", "-f", "query=\(Self.pullRequestQuery)"],
                                             spawner: spawner, timeout: timeout, environment: environment())
        guard result.ok else { return [] }
        return Self.parsePullRequests(result.stdout)
    }

    /// Brings a terminal to the front in the Herdr app. Returns whether the command ran and succeeded.
    package func focus(terminal address: String) async -> Bool {
        guard Self.isAddress(address) else { return false }
        let result = await CommandRunner.run(executable: "/usr/bin/env", arguments: ["herdr-app", "do", "agent.focus", "--terminal", address],
                                             spawner: spawner, timeout: timeout, environment: environment())
        return result.ok
    }

    // MARK: Parsing

    /// A terminal address is a short word of letters and digits. Anything else never reaches a command line.
    package static func isAddress(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 16 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// `hc ls --json`: `{"terminals":[{"address","agent","cwd","state","status","where"}]}`. Only live terminals count, and a terminal
    /// whose own `status` is not `needs-you`-compatible is still listed, because the label is what the caller filtered on.
    package static func parseTerminals(_ json: String) -> [NeedsYouEntry] {
        guard let data = json.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let terminals = root["terminals"] as? [[String: Any]] else { return [] }
        return terminals.compactMap { terminal in
            guard let address = terminal["address"] as? String, isAddress(address) else { return nil }
            if let state = terminal["state"] as? String, state != "live" { return nil }
            let place = (terminal["where"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let folder = (terminal["cwd"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
            let agent = terminal["agent"] as? String
            return NeedsYouEntry(id: "terminal:" + address, kind: .terminal(address: address), title: place ?? folder ?? address,
                                 detail: [agent, folder].compactMap { $0 }.joined(separator: " in "))
        }
    }

    /// The `gh api graphql` answer for `pullRequestQuery`. A pull request in both lists shows once, as a merge.
    package static func parsePullRequests(_ json: String) -> [NeedsYouEntry] {
        guard let data = json.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = root["data"] as? [String: Any] else { return [] }
        func nodes(_ key: String) -> [[String: Any]] {
            ((body[key] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).filter { $0["number"] != nil }
        }
        var entries: [NeedsYouEntry] = []
        for node in nodes("mine") where isReadyToMerge(node) {
            entries.append(entry(node, kind: .pullRequestToMerge, detail: "Green, ready to merge"))
        }
        for node in nodes("requested") {
            let candidate = entry(node, kind: .pullRequestToReview, detail: "Asks for your review")
            if !entries.contains(where: { $0.id == candidate.id }) { entries.append(candidate) }
        }
        return entries
    }

    private static func isReadyToMerge(_ node: [String: Any]) -> Bool {
        if node["isDraft"] as? Bool == true { return false }
        if node["mergeable"] as? String != "MERGEABLE" { return false }
        if let decision = node["reviewDecision"] as? String, decision == "CHANGES_REQUESTED" || decision == "REVIEW_REQUIRED" { return false }
        // Auto-merge merges it without the user.
        if let auto = node["autoMergeRequest"] as? [String: Any], !auto.isEmpty { return false }
        let commit = ((node["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["commit"] as? [String: Any]
        return (commit?["statusCheckRollup"] as? [String: Any])?["state"] as? String == "SUCCESS"
    }

    private static func entry(_ node: [String: Any], kind: NeedsYouEntry.Kind, detail: String) -> NeedsYouEntry {
        let number = node["number"] as? Int ?? 0
        let repository = (node["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? ""
        let url = (node["url"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        return NeedsYouEntry(id: "pr:\(repository)#\(number)", kind: kind, title: node["title"] as? String ?? "#\(number)",
                             detail: [repository.isEmpty ? "#\(number)" : "\(repository)#\(number)", detail].joined(separator: ", "), url: url)
    }

    /// The agent sessions stopped at a question or permission prompt. A session in a Herdr terminal already listed in `terminals` is left
    /// out, so one waiting agent shows once.
    package static func sessionEntries(_ sessions: [AgentSession], excluding terminals: [NeedsYouEntry] = []) -> [NeedsYouEntry] {
        let known = Set(terminals.compactMap { entry -> String? in
            if case .terminal(let address) = entry.kind { return address }
            return nil
        })
        return sessions.filter { $0.status == .needsInput && !$0.ended && !known.contains($0.origin.herdrTerminalID ?? "") }.map { session in
            NeedsYouEntry(id: "session:" + session.id, kind: .agentPrompt(sessionID: session.id), title: session.workspaceName,
                          detail: [session.source.displayName, session.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        }
    }
}
