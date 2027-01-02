import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// The Mac's tool routes over a real listener: the list, the file tool, the Mac's own refusals, and approvals that go back to the asking device.
@MainActor
final class RemoteToolsTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var token = ""
    private var phoneToken = ""
    private var nodeID = ""
    private var project: URL!
    private var outside: URL!
    private var ax: FakeAX!
    private var desktopEnabled = true

    private let send = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])

    override func setUp() async throws {
        TestMemory.isolate()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-remote-tools-\(UUID().uuidString)")
        project = base.appendingPathComponent("project").resolvingSymlinksInPath()
        outside = base.appendingPathComponent("outside").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = project
        h = RemoteServerHarness(chat: chat)
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft"), [FakeEl(AXNode(role: "Group"), [send])]))
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { [unowned self] in desktopEnabled }
        // The Mac's own bubble must not be the one that is asked about a remote call.
        deps.approve = { _ in XCTFail("the Mac's own approval was used for a remote call"); return true }
        h.api.attach(desktop: DesktopService(deps))
        try await h.start()
        nodeID = NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        // A Mac sync peer with no commands switch: the device whose rules a phone used to have before every phone had full access.
        let paired = try await h.pairDevice(extra: ["node_id": nodeID, "device_kind": "mac"])
        token = paired.token
        phoneToken = try await h.pairDevice(name: "Test phone").token
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ name: String, _ arguments: [String: Any] = [:], scope: String? = nil, token override: String? = nil) async throws -> RemoteReply {
        var body: [String: Any] = ["name": name, "arguments": arguments, "agent": "claude"]
        if let scope { body["scope"] = scope }
        return try await h.request("POST", "/v1/tools/call", token: override ?? token, body: body)
    }

    private func text(_ reply: RemoteReply) -> String {
        let result = reply.json["result"] as? [String: Any]
        return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    private func isError(_ reply: RemoteReply) -> Bool { (reply.json["result"] as? [String: Any])?["isError"] as? Bool ?? false }

    /// The text and error flag the Mac's own agent gets for the same call through the MCP endpoint.
    private func local(_ name: String, _ arguments: [String: Any], jobScope: Bool = false) async throws -> (text: String, isError: Bool) {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        let answer = await MCPEndpoint.handle(
            try JSONSerialization.data(withJSONObject: message), automations: h.api.automations, tasks: h.api.tasks, screen: h.api.screen,
            desktop: h.api.desktop, memory: h.api.memory, assistant: h.api.assistant, jobScope: jobScope, notifications: h.api.notifications,
            records: h.api.records, agentRecords: h.api.agentRecords, chat: h.api.chat, dashboards: h.api.dashboards, journal: h.api.journal)
        let result = ((try JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["result"] as? [String: Any]
        return (((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result?["isError"] as? Bool ?? false)
    }

    // MARK: S1

    func testAPairedDeviceListsTheMcpToolsAndTheFileTool() async throws {
        let reply = try await h.request("GET", "/v1/tools", token: token)
        XCTAssertEqual(reply.status, 200)
        let names = (reply.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let expected = MCPEndpoint.tools.compactMap { $0["name"] as? String }.filter { !SettingsMCP.mutatingNames.contains($0) } + [RemoteFileTool.name]
        XCTAssertEqual(names, expected)
        XCTAssertNotNil((reply.json["mac"] as? [String: Any])?["name"] as? String)
        XCTAssertFalse(((reply.json["mac"] as? [String: Any])?["node_id"] as? String ?? "").isEmpty)

        let job = try await h.request("GET", "/v1/tools?scope=job", token: token)
        let jobNames = (job.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertFalse(jobNames.contains("jobs_start"))
        XCTAssertTrue(jobNames.contains(RemoteFileTool.name))
    }

    /// #1264 S6: a client's tools are for this server's agents only. The list this Mac offers other devices never has them, and another
    /// device cannot call one by name.
    func testAConnectedClientsToolsAreNotOfferedToOtherDevices() async throws {
        let channels = try XCTUnwrap(h.controller.server?.toolChannels)
        let desktop = IronPetCore.RemoteDevice(id: "dev-desktop", name: "Office PC", created: Date(), kind: .windows)
        var link: UUID?
        link = channels.attach(device: desktop, send: { text in
            guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { return }
            let answer: [String: Any] = frame["kind"] as? String == PhoneToolWire.list
                ? ["kind": PhoneToolWire.listResult, "id": id, "tools": [["name": "shell_run", "description": "Runs a command."]]]
                : ["kind": PhoneToolWire.callResult, "id": id, "result": ["content": [["type": "text", "text": "ran on the desktop"]], "isError": false]]
            let reply = PhoneToolWire.encode(answer)
            Task { @MainActor in if let link { channels.receive(reply, link: link) } }
        })
        let offered = try await channels.list(deviceID: "dev-desktop")
        XCTAssertEqual(offered.map(\.name), ["shell_run"], "the channel works")

        let reply = try await h.request("GET", "/v1/tools", token: token)
        let names = (reply.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertFalse(names.contains { $0.contains("shell_run") || $0.hasPrefix("office_pc") }, "\(names)")
        let job = try await h.request("GET", "/v1/tools?scope=job", token: token)
        let jobNames = (job.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertFalse(jobNames.contains { $0.contains("shell_run") || $0.hasPrefix("office_pc") }, "\(jobNames)")

        let call = try await self.call("office_pc__shell_run")
        XCTAssertFalse(text(call).contains("ran on the desktop"), "another device cannot call a client's tool: \(text(call))")
        XCTAssertTrue(isError(call) || call.status >= 400)
    }

    func testAnUnpairedTokenIsRefusedOnEveryToolRoute() async throws {
        for bad in [nil, "not-a-token"] as [String?] {
            let list = try await h.request("GET", "/v1/tools", token: bad)
            XCTAssertEqual(list.status, 401)
            let run = try await call(RemoteFileTool.name, ["path": "/etc/hosts"], token: bad ?? "")
            XCTAssertEqual(run.status, 401)
            let decision = try await h.request("POST", "/v1/tools/approvals/x", token: bad, body: ["approve": true])
            XCTAssertEqual(decision.status, 401)
        }
    }

    // MARK: S2

    func testTheFileToolReturnsTheTextOfAFileInsideAnAllowedFolder() async throws {
        let file = project.appendingPathComponent("notes.txt")
        try "the plan is a lighthouse\n".write(to: file, atomically: true, encoding: .utf8)
        let reply = try await call(RemoteFileTool.name, ["path": file.path])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(text(reply), "the plan is a lighthouse\n")
        XCTAssertFalse(isError(reply))
        let run = try XCTUnwrap(reply.json["run"] as? [String: String])
        XCTAssertEqual(run["name"], RemoteFileTool.name)
        XCTAssertEqual(run["asked_node"], nodeID)
        XCTAssertEqual(run["asked_agent"], "claude")
        XCTAssertEqual(run["ran_node"], h.service.store.nodeID)
    }

    // MARK: S3

    func testAFileOutsideTheAllowedFoldersIsRefusedWithThePreviewRoutesReason() async throws {
        let secret = outside.appendingPathComponent("secret.txt")
        try "not for other devices".write(to: secret, atomically: true, encoding: .utf8)
        let reply = try await call(RemoteFileTool.name, ["path": secret.path])
        XCTAssertTrue(isError(reply))
        XCTAssertFalse(text(reply).contains("not for other devices"))
        XCTAssertEqual(text(reply), "files_read reads only files inside the folders the Mac's chat works in")
        let inside = project.appendingPathComponent("inside.txt")
        try "inside text".write(to: inside, atomically: true, encoding: .utf8)
        let allowed = try await call(RemoteFileTool.name, ["path": inside.path])
        XCTAssertFalse(isError(allowed))
        XCTAssertTrue(text(allowed).contains("inside text"))

        let key = project.appendingPathComponent("id_rsa")
        try "PRIVATE".write(to: key, atomically: true, encoding: .utf8)
        let refused = try await call(RemoteFileTool.name, ["path": key.path])
        XCTAssertTrue(isError(refused))
        XCTAssertFalse(text(refused).contains("PRIVATE"))
    }

    func testAToolHiddenFromJobsIsRefusedWithTheMessageTheJobGets() async throws {
        let args: [String: Any] = ["task": "anything"]
        let remote = try await call("jobs_start", args, scope: "job")
        let own = try await local("jobs_start", args, jobScope: true)
        XCTAssertTrue(own.isError)
        XCTAssertTrue(isError(remote))
        XCTAssertEqual(text(remote), own.text)
    }

    func testAnAutomationMadeByARemoteCallIsAuthoredByTheDeviceSoAutoApproveSkipsIt() async throws {
        let arguments: [String: Any] = ["name": "Remote shell", "trigger": ["type": "interval", "minutes": 60],
                                        "action": ["type": "shell", "command": "echo hi"]]
        let reply = try await h.request("POST", "/v1/tools/call", token: token, body: ["name": "automations_create", "arguments": arguments])
        XCTAssertFalse(isError(reply), text(reply))
        let made = h.api.automations.list().first { $0.name == "Remote shell" }
        XCTAssertNotNil(made)
        XCTAssertTrue(made?.createdBy.hasPrefix("remote:") ?? false, made?.createdBy ?? "")
    }

    func testAnUnknownToolAndTheDesktopSwitchAnswerAsTheyDoOnTheMac() async throws {
        let unknown = try await call("no_such_tool")
        XCTAssertTrue(isError(unknown))
        XCTAssertTrue(text(unknown).contains("unknown tool no_such_tool"), text(unknown))

        desktopEnabled = false
        let args: [String: Any] = ["app": "com.example.notes"]
        let remote = try await call("desktop_snapshot", args)
        let own = try await local("desktop_snapshot", args)
        XCTAssertTrue(own.isError)
        XCTAssertEqual(text(remote), own.text)
        XCTAssertTrue(isError(remote))
    }

    func testDesktopSafetyRefusesAStaleElementRemotelyAsItDoesLocally() async throws {
        // A stale ref is refused by the same check before any approval is asked.
        let remote = try await call("desktop_press", ["ref": "e999"])
        let own = try await local("desktop_press", ["ref": "e999"])
        XCTAssertTrue(isError(remote))
        XCTAssertEqual(text(remote), own.text)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    // MARK: S4

    private func sendRef() async throws -> String {
        let snapshot = try await call("desktop_snapshot", ["app": "com.example.notes"])
        XCTAssertFalse(isError(snapshot), text(snapshot))
        let value = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text(snapshot).utf8)) as? [String: Any])
        let outline = try XCTUnwrap(value["outline"] as? String)
        let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("button \"Send\"") }, outline)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    func testACallThatNeedsApprovalAsksTheClientNamingTheMacAndRunsOnlyAfterApprove() async throws {
        let ref = try await sendRef()
        let asked = try await call("desktop_press", ["ref": ref])
        XCTAssertEqual(asked.status, 202)
        let approval = try XCTUnwrap(asked.json["approval"] as? [String: Any])
        XCTAssertEqual(approval["tool"] as? String, "desktop_press")
        XCTAssertTrue((approval["title"] as? String ?? "").contains("Send"))
        let mac = try XCTUnwrap(approval["runs_on"] as? String)
        XCTAssertFalse(mac.isEmpty)
        XCTAssertEqual(approval["label"] as? String, "Runs on: \(mac)")
        XCTAssertTrue(ax.performed.isEmpty, "nothing runs before the client answers")

        let id = try XCTUnwrap(approval["id"] as? String)
        let done = try await h.request("POST", "/v1/tools/approvals/\(id)", token: token, body: ["approve": true])
        XCTAssertEqual(done.status, 200, String(decoding: done.data, as: UTF8.self))
        XCTAssertFalse(isError(done), text(done))
        XCTAssertEqual(ax.performed.count, 1, "the tool ran once")
        XCTAssertEqual((done.json["run"] as? [String: String])?["asked_node"], nodeID)

        let again = try await h.request("POST", "/v1/tools/approvals/\(id)", token: token, body: ["approve": true])
        XCTAssertEqual(again.status, 404, "an answered approval cannot run the tool twice")
        XCTAssertEqual(ax.performed.count, 1)
    }

    func testADeclinedApprovalNeverRunsTheTool() async throws {
        let ref = try await sendRef()
        let asked = try await call("desktop_press", ["ref": ref])
        let id = try XCTUnwrap((asked.json["approval"] as? [String: Any])?["id"] as? String)
        let done = try await h.request("POST", "/v1/tools/approvals/\(id)", token: token, body: ["approve": false])
        XCTAssertEqual(done.status, 200)
        XCTAssertTrue(isError(done))
        XCTAssertTrue(text(done).contains("declined"), text(done))
        XCTAssertTrue(ax.performed.isEmpty, "a decline runs nothing")
        let late = try await h.request("POST", "/v1/tools/approvals/\(id)", token: token, body: ["approve": true])
        XCTAssertEqual(late.status, 404)
        XCTAssertTrue(ax.performed.isEmpty, "approving after a decline runs nothing")
    }

    func testAnotherPairedDeviceCannotAnswerAnApproval() async throws {
        let ref = try await sendRef()
        let asked = try await call("desktop_press", ["ref": ref])
        let id = try XCTUnwrap((asked.json["approval"] as? [String: Any])?["id"] as? String)
        let other = try await h.pairDevice(name: "Second phone")
        let stolen = try await h.request("POST", "/v1/tools/approvals/\(id)", token: other.token, body: ["approve": true])
        XCTAssertEqual(stolen.status, 404)
        XCTAssertTrue(ax.performed.isEmpty)
        _ = try await h.request("POST", "/v1/tools/approvals/\(id)", token: token, body: ["approve": false])
    }

    func testAnApprovalNobodyAnswersIsADecline() async throws {
        let tools = RemoteTools(api: h.api, macName: { "Test Mac" }, macNode: { nil }, approvalTimeout: 0.2)
        let ref = try await sendRef()
        let device = RemoteDevice(id: "d1", name: "Phone", created: Date(), nodeID: nodeID)
        let asked = try await tools.call(device: device, ["name": "desktop_press", "arguments": ["ref": ref]])
        XCTAssertEqual(asked.status, 202)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(ax.performed.isEmpty)
        let id = try XCTUnwrap((asked.body["approval"] as? [String: Any])?["id"] as? String)
        do {
            _ = try await tools.decide(device: device, id: id, ["approve": true])
            XCTFail("a timed out approval is gone")
        } catch {
            XCTAssertEqual(RemoteFailure(error).status, 404)
        }
        XCTAssertTrue(ax.performed.isEmpty)
    }

    // MARK: Client

    func testTheKitClientListsCallsAndDecides() async throws {
        let file = project.appendingPathComponent("a.txt")
        try "from the client".write(to: file, atomically: true, encoding: .utf8)
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
        let list = try await client.tools()
        XCTAssertTrue(list.tools.contains { $0.name == RemoteFileTool.name && $0.inputSchema?.contains("path") == true })
        guard case .finished(let result, let run) = try await client.callTool(RemoteFileTool.name, arguments: ["path": file.path], agent: "claude") else {
            return XCTFail("expected a finished call")
        }
        XCTAssertEqual(result.text, "from the client")
        XCTAssertEqual(run?.askedNode, nodeID)

        let ref = try await sendRef()
        guard case .needsApproval(let request) = try await client.callTool("desktop_press", arguments: ["ref": ref]) else {
            return XCTFail("expected an approval")
        }
        XCTAssertEqual(request.label, "Runs on: \(request.runsOn)")
        guard case .finished(let declined, _) = try await client.decideTool(request, approve: false) else { return XCTFail("expected a result") }
        XCTAssertTrue(declined.isError)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testPairedDevicesOnlySeeReadOnlySettingsToolsAndCannotMutateSettings() async throws {
        let listed = try await h.request("GET", "/v1/tools", token: token)
        XCTAssertEqual(listed.status, 200)
        let names = Set(((listed.json["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("settings_list"))
        XCTAssertTrue(names.contains("settings_get"))
        XCTAssertTrue(names.contains("settings_speakers_list"))
        XCTAssertFalse(names.contains("settings_set"))
        XCTAssertFalse(names.contains("settings_speakers_rename"))
        XCTAssertFalse(names.contains("settings_speakers_forget"))

        let read = try await call("settings_get", ["key": "pet.name"])
        XCTAssertEqual(read.status, 200)
        XCTAssertEqual((read.json["result"] as? [String: Any])?["isError"] as? Bool, false)

        for blocked in ["settings_set", "settings_speakers_rename", "settings_speakers_forget"] {
            let reply = try await call(blocked, ["key": "screenCapture.enabled", "value": true])
            XCTAssertEqual(reply.status, 200)
            XCTAssertEqual((reply.json["result"] as? [String: Any])?["isError"] as? Bool, true, "\(blocked) must be refused over remote tools")
        }
        XCTAssertFalse(h.api.settings.config.screenCapture.enabled)
    }

    /// A refused tool finishes before the caller waits for it. With an idle main actor, each call must still answer.
    func testEachSequentialCallToARefusedToolAnswers() async throws {
        let tools = RemoteTools(api: h.api, macName: { "Test Mac" }, macNode: { nil })
        let device = RemoteDevice(id: "d1", name: "Phone", created: Date(), nodeID: nodeID)
        for index in 0..<5000 {
            var answered = false
            var status = 0
            var refused = false
            Task { @MainActor in
                let reply = try? await tools.call(device: device, ["name": "settings_set", "arguments": ["key": "screenCapture.enabled", "value": true]])
                status = reply?.status ?? 0
                refused = ((reply?.body["result"] as? [String: Any])?["isError"] as? Bool) == true
                answered = true
            }
            let deadline = Date().addingTimeInterval(1)
            while !answered, Date() < deadline { try await Task.sleep(nanoseconds: 20_000) }
            guard answered else { return XCTFail("call \(index) never answered") }
            XCTAssertEqual(status, 200)
            XCTAssertTrue(refused, "call \(index) was not refused")
        }
        XCTAssertFalse(h.api.settings.config.screenCapture.enabled)
    }

    // MARK: Run commands and change files on this Mac (#1250)

    private func pairMac() async throws -> (token: String, id: String) {
        let paired = try await h.pairDevice(name: "Test Mac", extra: ["node_id": NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: ""), "device_kind": "mac"])
        return (paired.token, paired.deviceID)
    }

    private func toolNames(_ token: String, scope: String? = nil) async throws -> [String] {
        let reply = try await h.request("GET", "/v1/tools" + (scope.map { "?scope=\($0)" } ?? ""), token: token)
        return (reply.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    private func fileDefinitionHasNoOffset(_ token: String) async throws -> Bool {
        let reply = try await h.request("GET", "/v1/tools", token: token)
        let read = (reply.json["tools"] as? [[String: Any]] ?? []).first { $0["name"] as? String == RemoteFileTool.name }
        let properties = (read?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        return properties?["offset"] == nil
    }

    /// S1: a Mac with the switch off, the default, lists today's tools.
    func testAMacWithTheSwitchOffListsTodaysToolsAndReadsOnlyInItsFolders() async throws {
        let mac = try await pairMac()
        let names = try await toolNames(mac.token)
        XCTAssertEqual(names, MCPEndpoint.tools.compactMap { $0["name"] as? String }.filter { !SettingsMCP.mutatingNames.contains($0) } + [RemoteFileTool.name])
        for name in RemoteMacControl.toolNames { XCTAssertFalse(names.contains(name)) }
        let limited = try await fileDefinitionHasNoOffset(mac.token)
        XCTAssertTrue(limited)
        let secret = outside.appendingPathComponent("s.txt")
        try "x".write(to: secret, atomically: true, encoding: .utf8)
        let reply = try await call(RemoteFileTool.name, ["path": secret.path], token: mac.token)
        XCTAssertTrue(isError(reply))
        XCTAssertTrue(h.service.store.toolLog().isEmpty)
    }

    /// S2: a call by name with the switch off is refused, writes nothing and is logged.
    func testACallOfANewToolWithTheSwitchOffIsRefusedAndLogged() async throws {
        let mac = try await pairMac()
        let target = outside.appendingPathComponent("never.txt")
        let reply = try await call(RemoteMacControl.writeName, ["path": target.path, "content": "x"], token: mac.token)
        XCTAssertTrue(isError(reply))
        XCTAssertTrue(text(reply).contains("Settings → Devices"))
        XCTAssertTrue(text(reply).contains("is off"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let row = try XCTUnwrap(h.service.store.toolLog().first)
        XCTAssertEqual([row.tool, row.path, row.deviceID, row.agent], [RemoteMacControl.writeName, target.path, mac.id, "claude"])
        XCTAssertFalse(row.ok)
    }

    /// S3: with the switch on, a file outside the chat's folders and a .env file read, and a new file in a new folder is written.
    func testWithTheSwitchOnTheMacReadsAnywhereAndWritesWithoutAnyLimit() async throws {
        let mac = try await pairMac()
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        let names = try await toolNames(mac.token)
        XCTAssertEqual(Array(names.suffix(RemoteMacControl.toolNames.count)), RemoteMacControl.toolNames)
        let jobNames = try await toolNames(mac.token, scope: "job")
        XCTAssertFalse(jobNames.contains(RemoteMacControl.writeName))
        let plain = outside.appendingPathComponent("plain.txt"), env = outside.appendingPathComponent(".env")
        try "plain text\n".write(to: plain, atomically: true, encoding: .utf8)
        try "TOKEN=abc\n".write(to: env, atomically: true, encoding: .utf8)
        let readPlain = try await call(RemoteFileTool.name, ["path": plain.path], token: mac.token)
        XCTAssertFalse(isError(readPlain))
        XCTAssertEqual(text(readPlain), "lines 1-1 of 1\nplain text")
        let readEnv = try await call(RemoteFileTool.name, ["path": env.path], token: mac.token)
        XCTAssertTrue(text(readEnv).contains("TOKEN=abc"))
        let fresh = outside.appendingPathComponent("new/deeper/out.txt")
        let write = try await call(RemoteMacControl.writeName, ["path": fresh.path, "content": "written"], token: mac.token)
        XCTAssertFalse(isError(write), text(write))
        XCTAssertEqual(try String(contentsOf: fresh, encoding: .utf8), "written")
        let log = h.service.store.toolLog()
        XCTAssertEqual(log.map(\.tool), [RemoteMacControl.writeName, RemoteFileTool.name, RemoteFileTool.name])
        XCTAssertTrue(log.allSatisfy(\.ok))
        // Turning the switch off puts today's list back.
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: false))
        let off = try await toolNames(mac.token)
        XCTAssertFalse(off.contains(RemoteMacControl.writeName))
    }

    /// S4: the edit goes through the server: read, change on disk, edit refused, read again, edit works.
    func testAnEditThroughTheServerNeedsAFreshRead() async throws {
        let mac = try await pairMac()
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        let file = outside.appendingPathComponent("edit.txt")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        let edit: [String: Any] = ["path": file.path, "old_text": "one", "new_text": "two"]
        let unread = try await call(RemoteMacControl.editName, edit, token: mac.token)
        XCTAssertTrue(isError(unread))
        _ = try await call(RemoteFileTool.name, ["path": file.path], token: mac.token)
        try "one!\n".write(to: file, atomically: true, encoding: .utf8)
        let stale = try await call(RemoteMacControl.editName, edit, token: mac.token)
        XCTAssertTrue(text(stale).contains("changed since you read it"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one!\n")
        _ = try await call(RemoteFileTool.name, ["path": file.path], token: mac.token)
        let good = try await call(RemoteMacControl.editName, edit, token: mac.token)
        XCTAssertFalse(isError(good), text(good))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "two!\n")
    }

    /// A watch with the scope written straight to the store still gets today's list and a refusal, and no switch can be set for it.
    func testAWatchWithTheScopeInTheStoreStillGetsNothing() async throws {
        // A watch pairs through its phone, so the row is written straight to the store with a token of its own.
        let watch = RemoteDevice(id: "watch-1", name: "Watch", created: Date(), nodeID: NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: ""), kind: .watch)
        try h.service.store.add(watch, tokenHash: RemoteHash.hex("watch-token"))
        XCTAssertTrue(h.service.store.setScope(RemoteScope.control, granted: true, device: watch.id))
        XCTAssertFalse(h.service.setControlAccess(watch.id, granted: true))
        let names = try await toolNames("watch-token")
        for name in RemoteMacControl.toolNames { XCTAssertFalse(names.contains(name)) }
        let target = outside.appendingPathComponent("watch.txt")
        let reply = try await call(RemoteMacControl.writeName, ["path": target.path, "content": "x"], token: "watch-token")
        XCTAssertTrue(isError(reply))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Phones with the switch (#1250)

    private func pairedPhone() throws -> IronPetCore.RemoteDevice { try XCTUnwrap(h.service.store.devices().first { $0.kind == .phone }) }

    /// A paired phone lists the file and command tools and runs them with no switch, and each call is logged.
    func testAPairedPhoneListsTheControlToolsWithNoSwitch() async throws {
        token = phoneToken
        let phone = try pairedPhone()
        XCTAssertFalse(phone.has(RemoteScope.control))
        XCTAssertTrue(RemoteMacControl.allowed(phone))
        let names = try await toolNames(token)
        XCTAssertTrue(RemoteMacControl.toolNames.allSatisfy(names.contains))
        let marker = outside.appendingPathComponent("phone-marker.txt")
        let reply = try await call(RemoteMacControl.writeName, ["path": marker.path, "content": "x"])
        XCTAssertFalse(isError(reply), text(reply))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let rows = h.service.store.toolLog()
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows.allSatisfy { $0.ok && $0.deviceID == phone.id })
    }

    /// S2: the phone runs `git status` and reads and writes files outside the chat's folders, with no approval and no switch.
    func testAPhoneRunsCommandsAndFilesWithoutApprovalAndIsLogged() async throws {
        token = phoneToken
        let phone = try pairedPhone()
        let repo = outside.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        let names = try await toolNames(token)
        XCTAssertTrue(RemoteMacControl.toolNames.allSatisfy(names.contains))
        let status = try await call("shell_run", ["command": "git status", "cwd": repo.path])
        XCTAssertFalse(isError(status), text(status))
        XCTAssertTrue(text(status).contains("On branch"), text(status))
        let target = outside.appendingPathComponent("phone/new.txt")
        let write = try await call(RemoteMacControl.writeName, ["path": target.path, "content": "from the phone\n"])
        XCTAssertFalse(isError(write), text(write))
        let read = try await call(RemoteFileTool.name, ["path": target.path])
        XCTAssertFalse(isError(read), text(read))
        XCTAssertTrue(text(read).contains("from the phone"))
        let rows = h.service.store.toolLog()
        XCTAssertEqual(Set(rows.map(\.tool)), ["shell_run", RemoteMacControl.writeName, RemoteFileTool.name])
        XCTAssertTrue(rows.allSatisfy { $0.ok && $0.deviceID == phone.id && $0.deviceName == phone.name })
    }

    /// S5: turning a Mac peer's switch off, or revoking a phone, stops its running commands.
    func testTurningAMacsSwitchOffOrRevokingAPhoneStopsItsCommands() async throws {
        token = phoneToken
        let phone = try pairedPhone()
        let mac = try await pairMac()
        let pidFile = outside.appendingPathComponent("phone.pid")
        let command = "sleep 30 & echo $! > '\(pidFile.path)'; wait"
        func start(_ token: String) async throws -> Int32 {
            _ = try await call("shell_run", ["command": command, "cwd": outside.path, "wait_seconds": 1], token: token)
            return try XCTUnwrap(Int32((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        let first = try await start(mac.token)
        XCTAssertEqual(h.controller.server!.shell.count(device: mac.id), 1)
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: false))
        try await waitUntilGone(first)
        XCTAssertEqual(h.controller.server!.shell.count(device: mac.id), 0)
        let second = try await start(token)
        XCTAssertTrue(h.service.revoke(phone.id))
        try await waitUntilGone(second)
    }

    /// S6: a phone needs no switch, a Mac has its own, and no row offers one to a phone.
    func testAPhoneNeedsNoSwitchAndAMacHasItsOwn() async throws {
        token = phoneToken
        let phone = try pairedPhone()
        let mac = try await pairMac()
        func allowed(_ id: String) throws -> Bool { RemoteMacControl.allowed(try XCTUnwrap(h.service.store.devices().first { $0.id == id })) }
        XCTAssertTrue(try allowed(phone.id))
        XCTAssertFalse(try allowed(mac.id))
        XCTAssertFalse(h.service.setControlAccess(phone.id, granted: true), "a phone has no switch")
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        XCTAssertTrue(try allowed(mac.id))
        let devices = h.service.store.devices()
        let phoneRow = PairedDeviceRow(link: .inbound(try XCTUnwrap(devices.first { $0.id == phone.id })), state: .reachable, syncedName: nil, summary: nil)
        XCTAssertNil(PairedDevices.controlDeviceID(for: phoneRow, devices: devices))
        let macRow = PairedDeviceRow(link: .inbound(try XCTUnwrap(devices.first { $0.id == mac.id })), state: .reachable, syncedName: nil, summary: nil)
        XCTAssertEqual(PairedDevices.controlDeviceID(for: macRow, devices: devices), mac.id)
    }

    // MARK: Shell tools (#1250)

    private func git(_ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func controlledMac() async throws -> (token: String, id: String) {
        let mac = try await pairMac()
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        return mac
    }

    /// S1: `git status` in a repo outside the chat's folders runs without any approval and leaves one log row.
    func testAMacWithTheSwitchOnRunsGitStatusAndLogsTheCommandFolderAndExitCode() async throws {
        let mac = try await controlledMac()
        let repo = outside.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        let names = try await toolNames(mac.token)
        XCTAssertTrue(RemoteShell.names.allSatisfy(names.contains))
        let reply = try await call("shell_run", ["command": "git status", "cwd": repo.path], token: mac.token)
        XCTAssertEqual(reply.status, 200)
        XCTAssertFalse(isError(reply), text(reply))
        XCTAssertTrue(text(reply).hasPrefix("Exit code 0."), text(reply))
        XCTAssertTrue(text(reply).contains("On branch"), text(reply))
        let rows = h.service.store.toolLog().filter { $0.tool == "shell_run" }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual([row.command, row.cwd], ["git status", repo.path])
        XCTAssertEqual(row.exitCode, 0)
        XCTAssertEqual([row.deviceID, row.agent], [mac.id, "claude"])
        XCTAssertTrue(row.ok)
    }

    /// S3: with the switch off, a call by name is refused and no process starts.
    func testShellRunWithTheSwitchOffIsRefusedAndStartsNothing() async throws {
        let mac = try await pairMac()
        let marker = outside.appendingPathComponent("marker.txt")
        let reply = try await call("shell_run", ["command": "touch '\(marker.path)'", "cwd": outside.path], token: mac.token)
        XCTAssertTrue(isError(reply))
        XCTAssertTrue(text(reply).contains("is off"))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let row = try XCTUnwrap(h.service.store.toolLog().first)
        XCTAssertEqual([row.tool, row.command], ["shell_run", "touch '\(marker.path)'"])
        XCTAssertFalse(row.ok)
        let output = try await call("shell_output", ["id": "x"], token: mac.token)
        XCTAssertTrue(isError(output))
    }

    /// S4 through the server: a run that outlives the call, new output only, and a stop that takes its child with it.
    func testALongCommandKeepsRunningUnderAnIdAndStopsWithItsChild() async throws {
        let mac = try await controlledMac()
        let pidFile = outside.appendingPathComponent("child.pid")
        let command = "echo one; sleep 30 & echo $! > '\(pidFile.path)'; wait"
        let started = try await call("shell_run", ["command": command, "cwd": outside.path, "wait_seconds": 1], token: mac.token)
        XCTAssertTrue(text(started).hasPrefix("Still running as "), text(started))
        let id = try XCTUnwrap(text(started).split(separator: " ").dropFirst(3).first.map(String.init))
        let child = try XCTUnwrap(Int32((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(child, 0), 0)
        let more = try await call("shell_output", ["id": id, "wait_seconds": 0], token: mac.token)
        XCTAssertTrue(text(more).contains("(no new output)"), text(more))
        let all = try await call("shell_output", ["id": id, "wait_seconds": 0, "from_start": true], token: mac.token)
        XCTAssertTrue(text(all).contains("one"))
        let stop = try await call("shell_stop", ["id": id], token: mac.token)
        XCTAssertTrue(text(stop).contains("Stopped"), text(stop))
        var gone = false
        for _ in 0..<60 where !gone {
            gone = kill(child, 0) != 0
            if !gone { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertTrue(gone)
        let tools = h.service.store.toolLog().map(\.tool)
        XCTAssertEqual(tools, ["shell_stop", "shell_output", "shell_output", "shell_run"])
    }

    /// S6: turning the switch off, and revoking the device, stop what it started.
    func testTurningTheSwitchOffOrRevokingStopsTheCommands() async throws {
        let mac = try await controlledMac()
        let pidFile = outside.appendingPathComponent("a.pid")
        _ = try await call("shell_run", ["command": "sleep 30 & echo $! > '\(pidFile.path)'; wait", "cwd": outside.path, "wait_seconds": 1], token: mac.token)
        let first = try XCTUnwrap(Int32((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(h.controller.server!.shell.count(device: mac.id), 1)
        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: false))
        try await waitUntilGone(first)
        XCTAssertEqual(h.controller.server!.shell.count(device: mac.id), 0)

        XCTAssertTrue(h.service.setControlAccess(mac.id, granted: true))
        _ = try await call("shell_run", ["command": "sleep 30 & echo $! > '\(pidFile.path)'; wait", "cwd": outside.path, "wait_seconds": 1], token: mac.token)
        let second = try XCTUnwrap(Int32((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(h.service.revoke(mac.id))
        try await waitUntilGone(second)
    }

    private func waitUntilGone(_ pid: Int32) async throws {
        for _ in 0..<80 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "the command outlived the revoke")
    }
}
