import XCTest
@testable import IronPetKit
@testable import IronPetCore

@MainActor
final class DashboardTerminalTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-terminal-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // S1 and S2: the matcher compares words.
    func testAnApprovedPrefixAllowsOnlyCommandsThatStartWithItsWords() async {
        let allowed: Set<String> = ["terminal:hc attach"]
        XCTAssertTrue(DashboardRuntime.terminalAllowed(["hc", "attach", "t5"], by: allowed))
        XCTAssertTrue(DashboardRuntime.terminalAllowed(["hc", "attach"], by: allowed))
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["zsh"], by: allowed))
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["hc", "rm"], by: allowed))
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["hcx", "attach"], by: allowed))
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["hc"], by: allowed))
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["hc attach", "t5"], by: allowed), "one argv word that contains a space is not two words")
        XCTAssertFalse(DashboardRuntime.terminalAllowed([], by: allowed))
    }

    func testRunApprovalDoesNotAllowATerminal() async {
        XCTAssertFalse(DashboardRuntime.terminalAllowed(["hc", "attach", "t5"], by: ["run:hc attach"]))
        XCTAssertFalse(DashboardRuntime.runAllowed("zsh", by: ["terminal:zsh"]))
    }

    private let script = """
        export default {
          view(ctx) { return Column([Terminal({ command: ctx.data.command, height: 200 })]); }
        };
        """

    private func node(command: [String], allowed: Set<String>) async throws -> DashboardNode {
        let out = try await DashboardRuntime.render(script: script, data: ["command": command], allowed: allowed, host: DashboardRuntime.Host())
        return try XCTUnwrap(out.root.children?.first)
    }

    // S1: an approved command becomes an approved node with its argv.
    func testAnApprovedTerminalRendersWithItsArgv() async throws {
        let terminal = try await node(command: ["hc", "attach", "t5"], allowed: ["terminal:hc attach"])
        XCTAssertEqual(terminal.type, "terminal")
        XCTAssertEqual(terminal.command, ["hc", "attach", "t5"])
        XCTAssertEqual(terminal.approved, true)
        XCTAssertEqual(terminal.height, 200)
    }

    // S2: a command outside the approved prefixes renders as not approved, and the rest of the view still draws.
    func testATerminalOutsideTheApprovedPrefixesIsNotApproved() async throws {
        let terminal = try await node(command: ["zsh"], allowed: ["terminal:hc attach"])
        XCTAssertEqual(terminal.type, "terminal")
        XCTAssertEqual(terminal.approved, false)
        let runOnly = try await node(command: ["hc", "attach", "t5"], allowed: ["run:hc attach"])
        XCTAssertEqual(runOnly.approved, false)
    }

    // A script that returns a plain object cannot mark its own terminal approved.
    func testAScriptCannotForgeTheApprovedFlag() async throws {
        let forged = "export default { view() { return Column([{ type: 'terminal', command: ['zsh'], approved: true }]); } };"
        let out = try await DashboardRuntime.render(script: forged, data: [:], allowed: ["terminal:hc attach"], host: DashboardRuntime.Host())
        XCTAssertEqual(out.root.children?.first?.approved, false)
        let ok = try await DashboardRuntime.render(script: forged.replacingOccurrences(of: "'zsh'", with: "'hc', 'attach'"), data: [:],
                                                   allowed: ["terminal:hc attach"], host: DashboardRuntime.Host())
        XCTAssertEqual(ok.root.children?.first?.approved, true)
    }

    func testAnEmptyCommandIsNotApproved() async throws {
        let terminal = try await node(command: [], allowed: ["terminal:hc attach"])
        XCTAssertEqual(terminal.approved, false)
    }

    // S3: widening the list asks again for the new entry only.
    func testWideningTheTerminalListAsksAgainForTheNewEntryOnly() async throws {
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        let script = "export default { view() { return Column([]); } };"
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: .init(terminal: ["hc attach"])), script: script)
        XCTAssertEqual(store.undecided("work"), ["terminal:hc attach"])
        try store.approve("work")
        XCTAssertEqual(store.undecided("work"), [])
        try store.update("work", manifest: DashboardManifest(title: "Work", capabilities: .init(terminal: ["hc attach", "zsh"])))
        XCTAssertEqual(store.undecided("work"), ["terminal:zsh"])
        XCTAssertEqual(store.allowed("work"), ["terminal:hc attach"])

        let capabilities = DashboardCapabilities(terminal: ["hc attach", "zsh"])
        let rows = capabilities.rows(newTokens: store.undecided("work"))
        XCTAssertEqual(rows.map(\.kind), ["terminal"])
        XCTAssertEqual(rows.first?.title, "Open terminals")
        XCTAssertEqual(rows.first?.isNew, true)
    }

    func testTheTerminalRowIsSeparateFromRunAndOnlyTheChangedRowIsNew() async {
        let capabilities = DashboardCapabilities(run: ["gh pr list"], terminal: ["hc attach"])
        let rows = capabilities.rows(newTokens: ["terminal:hc attach"])
        XCTAssertEqual(rows.map(\.kind), ["run", "terminal"])
        XCTAssertEqual(rows.map(\.isNew), [false, true])
        XCTAssertEqual(capabilities.tokens, ["run:gh pr list", "terminal:hc attach"])
    }

    func testTheManifestReadsAndWritesTheTerminalList() async throws {
        let decoded = try JSONDecoder().decode(DashboardCapabilities.self, from: Data(#"{"terminal":["hc attach"]}"#.utf8))
        XCTAssertEqual(decoded.terminal, ["hc attach"])
        XCTAssertEqual(decoded.run, [])
        let old = try JSONDecoder().decode(DashboardCapabilities.self, from: Data(#"{"run":["a"]}"#.utf8))
        XCTAssertEqual(old.terminal, [])
        XCTAssertFalse(DashboardCapabilities(terminal: ["zsh"]).isEmpty)
    }

    func testTheValidatorChecksTheTerminalList() async {
        func problem(_ terminal: [String]) -> String? {
            DashboardValidator.problem(manifest: DashboardManifest(title: "T", capabilities: .init(terminal: terminal)), script: "export default {}")
        }
        XCTAssertNil(problem(["hc attach"]))
        XCTAssertNotNil(problem([""]))
        XCTAssertNotNil(problem([" zsh"]))
        XCTAssertNotNil(problem(["hc\nattach"]))
    }
}
