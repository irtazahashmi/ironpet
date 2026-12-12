import XCTest
@testable import IronPetCore

// The tests write #!/bin/sh scripts and check their POSIX execute bit. Windows finds agent programs by file extension, and a skip in
// setUp does not stop corelibs XCTest from running the test body, so the class is left out there.
#if !os(Windows)
final class AgentProgramTests: XCTestCase {
    private var dir: URL!
    private var claude: ACPAgent { AgentCatalog.agent(id: "claude")! }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-program-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func script(_ name: String, executable: Bool = true) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\nexec true\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    func testEmptyFieldUsesTheDefaultCommand() throws {
        _ = try script(claude.command)
        for programs in [[:], ["claude": ""], ["claude": "  "]] as [[String: String]] {
            XCTAssertEqual(claude.program(programs: programs), claude.command)
            XCTAssertEqual(claude.executable(programs: programs, path: dir.path)?.path, dir.appendingPathComponent(claude.command).path)
        }
    }

    func testWrapperNameOnThePathIsResolved() throws {
        let wrapper = try script("my-claude")
        XCTAssertEqual(claude.executable(programs: ["claude": "my-claude"], path: dir.path)?.path, wrapper.path)
    }

    func testAbsolutePathIsResolved() throws {
        let wrapper = try script("abs-claude")
        XCTAssertEqual(claude.executable(programs: ["claude": wrapper.path], path: "/nowhere")?.path, wrapper.path)
    }

    func testInvalidValueDoesNotFallBackToTheDefault() throws {
        _ = try script(claude.command)
        XCTAssertNil(claude.executable(programs: ["claude": "nope"], path: dir.path))
        XCTAssertNil(claude.executable(programs: ["claude": try script("plain", executable: false).path], path: dir.path))
    }

    func testLaunchErrorNamesTheValue() {
        XCTAssertTrue(ACPLaunchError.programInvalid("/tmp/nope").errorDescription?.contains("/tmp/nope") == true)
    }

    func testPresentCountsAConfiguredProgramEvenWithoutTheDefault() throws {
        let wrapper = try script("only-wrapper")
        XCTAssertFalse(AgentCatalog.present(path: "/nowhere", programs: [:]).contains { $0.id == "claude" })
        XCTAssertTrue(AgentCatalog.present(path: "/nowhere", programs: ["claude": wrapper.path]).contains { $0.id == "claude" })
        XCTAssertFalse(AgentCatalog.present(path: "/nowhere", programs: ["claude": "/nope"]).contains { $0.id == "claude" })
    }

    func testDirectoryIsNotAnExecutable() {
        XCTAssertNil(claude.executable(programs: ["claude": dir.path], path: "/nowhere"))
    }

    func testLaunchRunsTheConfiguredProgramAndNeverFallsBack() throws {
        let gemini = AgentCatalog.agent(id: "gemini")!
        let wrapper = try script("abs-gemini")
        let launch = try ACPBackend.launch(for: gemini, spawner: POSIXProcessSpawner(), programs: ["gemini": wrapper.path])
        XCTAssertEqual(launch.executable.path, wrapper.path)
        XCTAssertThrowsError(try ACPBackend.launch(for: gemini, spawner: POSIXProcessSpawner(), programs: ["gemini": "/nope/gemini"])) { error in
            guard case ACPLaunchError.programInvalid("/nope/gemini") = error else { return XCTFail("got \(error)") }
        }
    }

    func testConfigReadsAChangedValueWithoutARestart() throws {
        let config = dir.appendingPathComponent("config.json")
        var c = Config()
        c.chat.agentPrograms = ["claude": "first"]
        try c.save(to: config)
        XCTAssertEqual(Config.load(from: config).config.chat.agentPrograms["claude"], "first")
        c.chat.agentPrograms = ["claude": " second "]
        try c.save(to: config)
        XCTAssertEqual(Config.load(from: config).config.chat.agentPrograms["claude"], "second")
    }

    /// Chats, background jobs, automations, meeting summaries and memory reflection all build an `ACPBackend(agent:spawner:)` and
    /// start the agent through `connect`, so one backend started with a recording spawner covers them.
    @MainActor
    func testABackendStartsTheConfiguredProgram() async throws {
        let gemini = AgentCatalog.agent(id: "gemini")!
        let wrapper = try script("backend-gemini")
        let spawner = RecordingSpawner()
        let backend = ACPBackend(agent: gemini, spawner: spawner)
        backend.programs = { ["gemini": wrapper.path] }
        await backend.runTurn(ACPTurn(prompt: "hi", preamble: "", workspace: dir, resume: nil, model: nil, images: [], files: [])) { _ in }
        XCTAssertEqual(spawner.executables.first, wrapper.path)

        let missing = RecordingSpawner()
        let broken = ACPBackend(agent: gemini, spawner: missing)
        broken.programs = { ["gemini": "/nope/gemini"] }
        await broken.runTurn(ACPTurn(prompt: "hi", preamble: "", workspace: dir, resume: nil, model: nil, images: [], files: [])) { _ in }
        XCTAssertTrue(missing.executables.isEmpty, "an invalid value starts nothing, not even the default")
    }

    /// No code outside the resolver may look an agent up by its default command.
    func testNothingLooksUpTheDefaultCommandDirectly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("LoginShell.find(agent.command"), "\(file.lastPathComponent) bypasses the Settings program")
            XCTAssertFalse(text.contains("LoginShell.find($0.command"), "\(file.lastPathComponent) bypasses the Settings program")
        }
    }
}

private final class RecordingSpawner: ProcessSpawner, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var executables: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    var isSupported: Bool { true }
    func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
        lock.lock(); recorded.append(spec.executable); lock.unlock()
        throw CocoaError(.fileNoSuchFile)
    }
    func shell(command: String, environment: [String: String]?) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
}
#endif
