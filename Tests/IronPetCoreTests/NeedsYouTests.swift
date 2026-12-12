import XCTest
@testable import IronPetCore

/// Answers `hc`, `gh` and `herdr-app` with fixed text by running `cat` on a file, so no real command runs.
private final class StubSpawner: ProcessSpawner, @unchecked Sendable {
    enum Reply { case output(String), fail, missing }
    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    private var calls: [[String]] = []
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-needsyou-\(UUID().uuidString)")

    init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func set(_ program: String, _ reply: Reply) { lock.withLock { replies[program] = reply } }
    var recorded: [[String]] { lock.withLock { calls } }

    func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
        // The provider runs `/usr/bin/env <program> ...`.
        let program = spec.arguments.first ?? ""
        let reply: Reply = lock.withLock {
            calls.append(spec.arguments)
            return replies[program] ?? .missing
        }
        switch reply {
        case .missing: throw CocoaError(.fileNoSuchFile)
        case .fail: return try POSIXProcessSpawner().spawn(ProcessSpec(executable: "/bin/sh", arguments: ["-c", "exit 3"]))
        case .output(let text):
            let file = folder.appendingPathComponent(UUID().uuidString)
            try text.write(to: file, atomically: true, encoding: .utf8)
            return try POSIXProcessSpawner().spawn(ProcessSpec(executable: "/bin/cat", arguments: [file.path]))
        }
    }

    func shell(command: String, environment: [String: String]?) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
}

private let oneTerminal = """
{"hidden_finished":0,"terminals":[{"address":"t17q","agent":"claude-code","cwd":"/Users/me/Projects/herdr-mods","state":"live","status":"done","turn":2,"where":"PR panel full comments / orchestrator"}]}
"""

private func pullRequest(number: Int, title: String = "A change", draft: Bool = false, mergeable: String = "MERGEABLE", decision: String? = "APPROVED",
                         checks: String? = "SUCCESS", auto: Bool = false) -> String {
    let rollup = checks.map { #"{"state":"\#($0)"}"# } ?? "null"
    return """
    {"number":\(number),"title":"\(title)","url":"https://github.com/acme/app/pull/\(number)","isDraft":\(draft),"mergeable":"\(mergeable)",
     "reviewDecision":\(decision.map { "\"\($0)\"" } ?? "null"),"autoMergeRequest":\(auto ? #"{"enabledAt":"2026-01-01"}"# : "null"),
     "repository":{"nameWithOwner":"acme/app"},"commits":{"nodes":[{"commit":{"statusCheckRollup":\(rollup)}}]}}
    """
}

private func graphql(mine: [String], requested: [String]) -> String {
    #"{"data":{"mine":{"nodes":[\#(mine.joined(separator: ","))]},"requested":{"nodes":[\#(requested.joined(separator: ","))]}}}"#
}

@MainActor
final class NeedsYouTests: XCTestCase {
    // S1
    func testLabelledTerminalIsListedWithAFocusTarget() async throws {
        #if os(Windows)
        throw XCTSkip("starts /bin/sh and /bin/cat through POSIXProcessSpawner, which is a stub on Windows")
        #endif
        let spawner = StubSpawner()
        spawner.set("hc", .output(oneTerminal))
        let entries = await NeedsYouProvider(spawner: spawner).terminals()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.kind, .terminal(address: "t17q"))
        XCTAssertEqual(entries.first?.title, "PR panel full comments / orchestrator")
        XCTAssertEqual(spawner.recorded.first, ["hc", "ls", "--label", "hr.status=needs-you", "--json"])
    }

    func testFocusRunsHerdrAppOnlyForAPlainAddress() async throws {

        #if os(Windows)

        throw XCTSkip("starts /bin/sh and /bin/cat through POSIXProcessSpawner, which is a stub on Windows")

        #endif
        let spawner = StubSpawner()
        spawner.set("herdr-app", .output(""))
        let provider = NeedsYouProvider(spawner: spawner)
        let focused = await provider.focus(terminal: "t17q")
        XCTAssertTrue(focused)
        XCTAssertEqual(spawner.recorded.last, ["herdr-app", "do", "agent.focus", "--terminal", "t17q"])
        let refused = await provider.focus(terminal: "t1; rm -rf /")
        XCTAssertFalse(refused)
        XCTAssertEqual(spawner.recorded.count, 1)
    }

    // S2
    func testEntryDisappearsOnTheNextRefreshWhenTheLabelIsGone() async throws {
        #if os(Windows)
        throw XCTSkip("starts /bin/sh and /bin/cat through POSIXProcessSpawner, which is a stub on Windows")
        #endif
        let spawner = StubSpawner()
        spawner.set("hc", .output(oneTerminal))
        spawner.set("gh", .output(graphql(mine: [], requested: [])))
        let api = NeedsYouAPI(provider: NeedsYouProvider(spawner: spawner), sessions: { [] })
        await api.refresh()
        XCTAssertEqual(api.entries.map(\.id), ["terminal:t17q"])
        spawner.set("hc", .output(#"{"hidden_finished":0,"terminals":[]}"#))
        await api.refresh()
        XCTAssertTrue(api.entries.isEmpty)
    }

    func testGitHubIsReadAtItsOwnSlowerInterval() async {
        let spawner = StubSpawner()
        spawner.set("hc", .output(#"{"terminals":[]}"#))
        spawner.set("gh", .output(graphql(mine: [pullRequest(number: 1)], requested: [])))
        var clock = Date(timeIntervalSince1970: 1000)
        let api = NeedsYouAPI(provider: NeedsYouProvider(spawner: spawner), sessions: { [] })
        api.now = { clock }
        await api.refresh()
        clock += 10
        await api.refresh()
        XCTAssertEqual(spawner.recorded.filter { $0.first == "gh" }.count, 1)
        XCTAssertEqual(spawner.recorded.filter { $0.first == "hc" }.count, 2)
        clock += 61
        await api.refresh()
        XCTAssertEqual(spawner.recorded.filter { $0.first == "gh" }.count, 2)
    }

    // S3
    func testSessionStoppedAtAPromptIsListedAndOneThatResumedIsNot() {
        var waiting = AgentSession(id: "claude:1", source: .claude, status: .needsInput, prompt: "Migrate the db")
        waiting.origin.workspace = "/Users/me/Projects/app"
        let running = AgentSession(id: "claude:2", source: .claude, status: .running)
        var gone = AgentSession(id: "claude:3", source: .codex, status: .needsInput)
        gone.ended = true
        let entries = NeedsYouProvider.sessionEntries([waiting, running, gone])
        XCTAssertEqual(entries.map(\.id), ["session:claude:1"])
        XCTAssertEqual(entries.first?.kind, .agentPrompt(sessionID: "claude:1"))
        waiting.status = .running
        XCTAssertTrue(NeedsYouProvider.sessionEntries([waiting]).isEmpty)
    }

    func testASessionInAListedHerdrTerminalShowsOnce() {
        var session = AgentSession(id: "claude:1", source: .claude, status: .needsInput)
        session.origin.herdrTerminalID = "t17q"
        let terminal = NeedsYouEntry(id: "terminal:t17q", kind: .terminal(address: "t17q"), title: "x", detail: "")
        XCTAssertTrue(NeedsYouProvider.sessionEntries([session], excluding: [terminal]).isEmpty)
        XCTAssertEqual(NeedsYouProvider.sessionEntries([session]).count, 1)
    }

    // S4
    func testGreenPullRequestAndReviewRequestAreListedWithLinks() async throws {
        #if os(Windows)
        throw XCTSkip("starts /bin/sh and /bin/cat through POSIXProcessSpawner, which is a stub on Windows")
        #endif
        let spawner = StubSpawner()
        spawner.set("gh", .output(graphql(mine: [pullRequest(number: 5, title: "Ready")], requested: [pullRequest(number: 9, title: "Please look")])))
        let entries = await NeedsYouProvider(spawner: spawner).pullRequests()
        XCTAssertEqual(entries.map(\.kind), [.pullRequestToMerge, .pullRequestToReview])
        XCTAssertEqual(entries.map(\.url?.absoluteString), ["https://github.com/acme/app/pull/5", "https://github.com/acme/app/pull/9"])
        XCTAssertEqual(entries.first?.title, "Ready")
    }

    func testPullRequestsThatAreNotReadyAreSkipped() {
        let mine = [
            pullRequest(number: 1, checks: "PENDING"), pullRequest(number: 2, checks: "FAILURE"), pullRequest(number: 3, checks: nil),
            pullRequest(number: 4, draft: true), pullRequest(number: 5, mergeable: "CONFLICTING"),
            pullRequest(number: 6, decision: "CHANGES_REQUESTED"), pullRequest(number: 7, decision: "REVIEW_REQUIRED"),
            pullRequest(number: 8, auto: true), pullRequest(number: 10, decision: nil),
        ]
        let entries = NeedsYouProvider.parsePullRequests(graphql(mine: mine, requested: []))
        XCTAssertEqual(entries.map(\.id), ["pr:acme/app#10"])
    }

    func testMergedPullRequestAndGivenReviewDropOutOnTheNextRead() async throws {

        #if os(Windows)

        throw XCTSkip("starts /bin/sh and /bin/cat through POSIXProcessSpawner, which is a stub on Windows")

        #endif
        let spawner = StubSpawner()
        spawner.set("hc", .output(#"{"terminals":[]}"#))
        spawner.set("gh", .output(graphql(mine: [pullRequest(number: 5)], requested: [pullRequest(number: 9)])))
        let api = NeedsYouAPI(provider: NeedsYouProvider(spawner: spawner), sessions: { [] })
        await api.refresh()
        XCTAssertEqual(api.entries.count, 2)
        spawner.set("gh", .output(graphql(mine: [], requested: [])))
        await api.refresh(force: true)
        XCTAssertTrue(api.entries.isEmpty)
    }

    func testAPullRequestInBothListsShowsOnceAsAMerge() {
        let same = pullRequest(number: 5)
        let entries = NeedsYouProvider.parsePullRequests(graphql(mine: [same], requested: [same]))
        XCTAssertEqual(entries.map(\.kind), [.pullRequestToMerge])
    }

    func testOnlyHTTPSLinksAreKept() {
        let node = pullRequest(number: 5).replacingOccurrences(of: "https://github.com", with: "file://")
        XCTAssertNil(NeedsYouProvider.parsePullRequests(graphql(mine: [node], requested: [])).first?.url)
    }

    // S5
    func testMissingOrFailingCommandsGiveAnEmptyList() async {
        let spawner = StubSpawner()
        let api = NeedsYouAPI(provider: NeedsYouProvider(spawner: spawner), sessions: { [] })
        await api.refresh()
        XCTAssertTrue(api.entries.isEmpty, "both commands missing")
        spawner.set("hc", .fail)
        spawner.set("gh", .fail)
        await api.refresh(force: true)
        XCTAssertTrue(api.entries.isEmpty, "both commands exit with an error")
        spawner.set("hc", .output("not json"))
        spawner.set("gh", .output("{\"errors\":[{\"message\":\"bad credentials\"}]}"))
        await api.refresh(force: true)
        XCTAssertTrue(api.entries.isEmpty, "garbage output")
    }

    func testSessionsStillShowWhenBothCommandsFail() async {
        let waiting = AgentSession(id: "claude:1", source: .claude, status: .needsInput)
        let api = NeedsYouAPI(provider: NeedsYouProvider(spawner: StubSpawner()), sessions: { [waiting] })
        await api.refresh()
        XCTAssertEqual(api.entries.map(\.id), ["session:claude:1"])
    }
}
