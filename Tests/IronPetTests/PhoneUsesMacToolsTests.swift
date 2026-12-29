import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// The phone's agent loop against a real Mac listener: a scripted model calls the Mac's tools through `MacTools` and `IronPetClient`.
@MainActor
final class PhoneUsesMacToolsTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var token = ""
    private var project: URL!
    private var ax: FakeAX!

    /// A model that answers each request with the next script entry, and keeps the requests it got.
    private final class ScriptedModel: AgentTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String]
        init(_ answers: [String]) { self.answers = answers }
        func lines(for request: AgentHTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock(); let text = answers.isEmpty ? "" : answers.removeFirst(); lock.unlock()
            return AsyncThrowingStream { continuation in
                for line in text.components(separatedBy: "\n") { continuation.yield(line) }
                continuation.finish()
            }
        }
    }

    private struct Key: AgentKeyProviding { func apiKey(for provider: AgentProvider) -> String? { "sk" } }

    /// Answers an approval with a fixed decision, and records what the Mac had done at that moment.
    private final class Approver: MacToolApprover, @unchecked Sendable {
        let allow: Bool
        let performedSoFar: @Sendable () -> Int
        private(set) var runsOn: [String] = []
        private(set) var performedWhenAsked: [Int] = []
        init(allow: Bool, performedSoFar: @escaping @Sendable () -> Int) { self.allow = allow; self.performedSoFar = performedSoFar }
        func approve(title: String, detail: String, runsOn: String) async -> Bool {
            self.runsOn.append(runsOn); performedWhenAsked.append(performedSoFar())
            return allow
        }
    }

    private static func toolCall(_ name: String, _ arguments: String) -> String {
        let escaped = arguments.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        event: message_start
        data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"x","stop_reason":null}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"\(name)","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\(escaped)"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null}}

        event: message_stop
        data: {"type":"message_stop"}

        """
    }

    private static let finalText = """
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Done."}}

        event: message_stop
        data: {"type":"message_stop"}

        """

    override func setUp() async throws {
        TestMemory.isolate()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-phone-mac-tools-\(UUID().uuidString)")
        project = base.appendingPathComponent("project").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = project
        h = RemoteServerHarness(chat: chat)
        let send = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft"), [FakeEl(AXNode(role: "Group"), [send])]))
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in XCTFail("the Mac's own approval was used for a call from the phone"); return true }
        h.api.attach(desktop: DesktopService(deps))
        try await h.start()
        let paired = try await h.pairDevice(extra: ["node_id": NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: ""), "device_kind": "phone"])
        token = paired.token
    }

    override func tearDown() async throws { await h.stop() }

    private func client() -> IronPetClient {
        IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
    }

    private func macTools(approver: any MacToolApprover) async -> MacTools {
        await MacTools.load([MacToolTarget(deviceID: "mac", name: "Paired Mac", remote: client())], approver: approver, timeout: 3)
    }

    private func loop(_ model: ScriptedModel, _ tools: MacTools) -> AgentLoop {
        AgentLoop(transport: model, keys: Key(), tools: tools.tools, system: PhoneAgentPrompt.system(skills: [], standalone: true, macs: tools.promptNote))
    }

    private func toolText(_ turns: [AgentTurn]) -> [AgentToolResult] {
        turns.flatMap { turn -> [AgentToolResult] in if case .toolResults(let results) = turn { return results } else { return [] } }
    }

    private func sendRef() async throws -> String {
        let reply = try await h.request("POST", "/v1/tools/call", token: token, body: ["name": "desktop_snapshot", "arguments": ["app": "com.example.notes"]])
        let result = reply.json["result"] as? [String: Any]
        let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let value = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let outline = try XCTUnwrap(value["outline"] as? String)
        let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("button \"Send\"") }, outline)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    // MARK: S1

    func testThePhoneAgentReadsAFileOnTheMacThroughATypeNamedForTheMac() async throws {
        let file = project.appendingPathComponent("notes.txt")
        try "the plan is a lighthouse\n".write(to: file, atomically: true, encoding: .utf8)
        let tools = await macTools(approver: Approver(allow: true, performedSoFar: { 0 }))
        let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__files_read") }?.name)
        let macName = try XCTUnwrap(tools.macName(forToolNamed: name))
        XCTAssertEqual(name, "\(MacTools.prefixBase(for: macName))__files_read", "the tool name starts with the Mac's name, \(macName)")
        XCTAssertEqual(tools.run(forToolNamed: name)?.name, "files_read")

        let model = ScriptedModel([Self.toolCall(name, "{\"path\":\"\(file.path)\"}"), Self.finalText])
        let turns = try await loop(model, tools).run("read notes.txt on my Mac", history: [], config: AgentConfig())
        let results = toolText(turns)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].name, name)
        XCTAssertEqual(results[0].text, "the plan is a lighthouse\n", "the answer holds the file's text")
        XCTAssertFalse(results[0].isError)
    }

    /// Fixed names, so every computer checks a hyphen, an apostrophe and a plain name, whatever it is called itself.
    func testAToolCarriesTheMacsNameWhateverTheMacIsCalled() async throws {
        for (macName, prefix) in [("M-4 Pro", "m_4_pro"), ("Al's Mac", "al_s_mac"), ("Studio2", "studio2")] {
            h.service.hostName = { macName }
            let tools = await macTools(approver: Approver(allow: true, performedSoFar: { 0 }))
            let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__files_read") }?.name)
            XCTAssertEqual(name, "\(prefix)__files_read")
            XCTAssertEqual(tools.macName(forToolNamed: name), macName)
        }
    }

    func testAFileTheMacRefusesIsARefusalTheAgentSeesAndThePhoneDoesNotBypass() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).txt")
        try "private".write(to: outside, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let tools = await macTools(approver: Approver(allow: true, performedSoFar: { 0 }))
        let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__files_read") }?.name)
        let model = ScriptedModel([Self.toolCall(name, "{\"path\":\"\(outside.path)\"}"), Self.finalText])
        let results = toolText(try await loop(model, tools).run("read it", history: [], config: AgentConfig()))
        XCTAssertTrue(results[0].isError)
        XCTAssertFalse(results[0].text.contains("private"))
    }

    // MARK: S2

    func testAnApprovalNamesTheMacAndTheToolRunsOnlyAfterApprove() async throws {
        let ref = try await sendRef()
        let ax = ax!
        let approver = Approver(allow: true, performedSoFar: { ax.performed.count })
        let tools = await macTools(approver: approver)
        let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__desktop_press") }?.name)
        let model = ScriptedModel([Self.toolCall(name, "{\"ref\":\"\(ref)\"}"), Self.finalText])
        let results = toolText(try await loop(model, tools).run("press send", history: [], config: AgentConfig()))
        XCTAssertEqual(approver.runsOn.count, 1)
        XCTAssertEqual(approver.runsOn.first, tools.macName(forToolNamed: name), "the card says Runs on the Mac's own name")
        XCTAssertEqual(approver.performedWhenAsked, [0], "nothing ran before the phone answered")
        XCTAssertEqual(ax.performed.count, 1, "the tool ran once, after approve")
        XCTAssertFalse(results[0].isError, results[0].text)
    }

    func testADeclinedApprovalRunsNothing() async throws {
        let ref = try await sendRef()
        let ax = ax!
        let approver = Approver(allow: false, performedSoFar: { ax.performed.count })
        let tools = await macTools(approver: approver)
        let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__desktop_press") }?.name)
        let model = ScriptedModel([Self.toolCall(name, "{\"ref\":\"\(ref)\"}"), Self.finalText])
        let results = toolText(try await loop(model, tools).run("press send", history: [], config: AgentConfig()))
        XCTAssertEqual(approver.runsOn.count, 1)
        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(ax.performed.isEmpty, "a decline runs nothing")
    }

    // MARK: S3

    func testAMacThatIsOffHasNoToolsAndNothingRunsWhenItComesBack() async throws {
        let ref = try await sendRef()
        let ax = ax!
        let tools = await macTools(approver: Approver(allow: true, performedSoFar: { ax.performed.count }))
        let name = try XCTUnwrap(tools.tools.first { $0.name.hasSuffix("__desktop_press") }?.name)
        XCTAssertTrue(tools.unreachable.isEmpty)

        await h.stop()
        // A request that starts now finds no tools, and the prompt tells the model to say the Mac is not reachable.
        let off = await macTools(approver: Approver(allow: true, performedSoFar: { 0 }))
        XCTAssertTrue(off.tools.isEmpty, "the Mac's tools leave the list")
        XCTAssertEqual(off.unreachable, ["Paired Mac"])
        XCTAssertTrue(off.promptNote?.contains("not reachable") == true)
        XCTAssertTrue(off.promptNote?.contains("did not queue") == true)

        // A call the model still makes with the list it had fails at once as not reachable.
        let model = ScriptedModel([Self.toolCall(name, "{\"ref\":\"\(ref)\"}"), Self.finalText])
        let results = toolText(try await loop(model, tools).run("press send", history: [], config: AgentConfig()))
        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(results[0].text.contains("not reachable"), results[0].text)
        XCTAssertTrue(results[0].text.contains("nothing is queued"), results[0].text)

        try await h.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(ax.performed.isEmpty, "the call did not wait for the Mac and did not run when it came back")
        let back = await macTools(approver: Approver(allow: true, performedSoFar: { 0 }))
        XCTAssertFalse(back.tools.isEmpty, "the list follows reachability back")
        XCTAssertTrue(back.unreachable.isEmpty)
    }
}
