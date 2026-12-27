import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// The Mac's agent calling the tools of other devices through ironpet's MCP endpoint: `tools/list` and `tools/call`.
@MainActor
final class MacUsesDeviceToolsTests: XCTestCase {
    private let thisMac = "node-this-mac"

    /// A Mac that answers like `RemoteTools`: a call to `needs_approval` waits for `decide`, and runs only after approve.
    private final class FakeMac: DeviceToolRemote, @unchecked Sendable {
        let name: String
        let node: String
        private let lock = NSLock()
        private var _up = true
        private var _ran: [String] = []
        private var _pending: [String: String] = [:]

        init(name: String, node: String) { self.name = name; self.node = node }

        private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        var up: Bool { get { sync { _up } } set { sync { _up = newValue } } }
        var ran: [String] { sync { _ran } }

        func list() async throws -> DeviceToolList {
            guard up else { throw ClientError.transport("offline") }
            return DeviceToolList(name: name, node: node, tools: [RemoteTool(name: "files_read", description: "Reads a file."), RemoteTool(name: "needs_approval", description: "Asks first.")])
        }

        func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome {
            guard up else { throw ClientError.transport("offline") }
            if name == "needs_approval" {
                sync { _pending["a1"] = name }
                return .needsApproval(approval())
            }
            sync { _ran.append(name) }
            return .finished(RemoteToolResult(text: "read on \(self.name)", isError: false), run: ToolRun(name: name, askedNode: "node-this-mac", askedAgent: agent, ranNode: node))
        }

        func decide(_ request: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
            guard up else { throw ClientError.transport("offline") }
            sync { if let tool = _pending.removeValue(forKey: request.id), approve { _ran.append(tool) } }
            return .finished(RemoteToolResult(text: approve ? "done on \(name)" : "declined", isError: !approve), run: nil)
        }

        private func approval() -> RemoteToolApprovalRequest {
            let json = #"{"id":"a1","tool":"needs_approval","title":"press Return","detail":"in Notes","runs_on":"\#(name)","label":"Runs on: \#(name)"}"#
            return try! JSONDecoder().decode(RemoteToolApprovalRequest.self, from: Data(json.utf8))
        }
    }

    /// The phone side of a tool channel, with a fake calendar.
    private final class FakePhone: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calendarCalls: Int { lock.lock(); defer { lock.unlock() }; return count }
        func called() { lock.lock(); count += 1; lock.unlock() }
    }

    private func attachPhone(_ channels: DeviceToolChannels, device: IronPetCore.RemoteDevice, phone: FakePhone) -> UUID {
        var link: UUID?
        link = channels.attach(device: device, send: { text in
            guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { return }
            var answer: [String: Any]
            if frame["kind"] as? String == PhoneToolWire.list {
                answer = ["kind": PhoneToolWire.listResult, "id": id, "tools": [["name": "calendar_events", "description": "Lists calendar events.",
                                                                                  "inputSchema": ["type": "object", "properties": ["day": ["type": "string"]]]]]]
            } else {
                phone.called()
                answer = ["kind": PhoneToolWire.callResult, "id": id, "result": ["content": [["type": "text", "text": "09:00 Dentist, 14:00 Review"]], "isError": false]]
            }
            let reply = PhoneToolWire.encode(answer)
            Task { @MainActor in if let link { channels.receive(reply, link: link) } }
        })
        return link!
    }

    private func rpc(_ devices: DeviceTools, _ method: String, _ params: [String: Any] = [:]) async -> [String: Any] {
        let body = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = await MCPEndpoint.handle(body, automations: nil, tasks: nil, devices: devices)
        return ((try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
    }

    private func names(_ result: [String: Any]) -> [String] { (result["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }

    private func text(_ result: [String: Any]) -> String {
        ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    func testS1PhoneCalendarThroughMCP() async throws {
        let channels = DeviceToolChannels(macNode: { "node-this-mac" })
        let device = IronPetCore.RemoteDevice(id: "dev-phone", name: "Ada's iPhone", created: Date(), nodeID: "node-phone", kind: .phone)
        let phone = FakePhone()
        _ = attachPhone(channels, device: device, phone: phone)
        let devices = DeviceTools(asker: { "node-this-mac" }, approver: { _, _, _ in false }, targets: {
            channels.reachable.map { DeviceToolTarget(id: $0.id, name: $0.name, remote: ChannelDeviceRemote(channels: channels, device: $0)) }
        })

        let listed = names(await rpc(devices, "tools/list"))
        XCTAssertTrue(listed.contains("ada_s_iphone__calendar_events"), "\(listed)")
        XCTAssertTrue(listed.contains("tasks_list") || listed.count > 1, "the Mac's own tools stay")

        let result = await rpc(devices, "tools/call", ["name": "ada_s_iphone__calendar_events", "arguments": ["day": "today"]])
        XCTAssertEqual(text(result), "09:00 Dentist, 14:00 Review")
        XCTAssertEqual(result["isError"] as? Bool, false)
        XCTAssertEqual(phone.calendarCalls, 1)

        let outcome = await devices.call("ada_s_iphone__calendar_events", arguments: [:], agent: nil)
        XCTAssertEqual(outcome.run?.askedNode, "node-this-mac")
        XCTAssertEqual(outcome.run?.ranNode, "node-phone")
        XCTAssertEqual(devices.ranNode(forToolNamed: "mcp__ironpet__ada_s_iphone__calendar_events"), "node-phone")
    }

    func testS2ApprovalNamesTheOtherMacAndRunsOnlyAfterAllow() async throws {
        let studio = FakeMac(name: "Studio", node: "node-studio")
        let laptop = FakeMac(name: "Laptop", node: "node-laptop")
        var asked: [(String, String)] = []
        var ranWhenAsked: [Int] = []
        var allow = false
        let devices = DeviceTools(asker: { "node-this-mac" }, approver: { title, _, runsOn in
            asked.append((title, runsOn)); ranWhenAsked.append(studio.ran.count + laptop.ran.count)
            return allow
        }, targets: {
            [DeviceToolTarget(id: "node-studio", name: "Studio", remote: studio), DeviceToolTarget(id: "node-laptop", name: "Laptop", remote: laptop)]
        })
        let listed = names(await rpc(devices, "tools/list"))
        XCTAssertTrue(listed.contains("studio__files_read") && listed.contains("laptop__files_read"))

        let declined = await rpc(devices, "tools/call", ["name": "studio__needs_approval"])
        XCTAssertEqual(declined["isError"] as? Bool, true)
        XCTAssertEqual(asked.first?.1, "Studio")
        XCTAssertEqual(ranWhenAsked, [0], "nothing ran before the answer")
        XCTAssertTrue(studio.ran.isEmpty, "a decline runs nothing")

        allow = true
        let allowed = await rpc(devices, "tools/call", ["name": "studio__needs_approval"])
        XCTAssertEqual(allowed["isError"] as? Bool, false)
        XCTAssertEqual(text(allowed), "done on Studio")
        XCTAssertEqual(studio.ran, ["needs_approval"])
        XCTAssertTrue(laptop.ran.isEmpty)
        XCTAssertEqual(asked.last?.1, "Studio")
    }

    func testS3UnreachableDeviceLeavesTheListAndNothingRunsLater() async throws {
        let studio = FakeMac(name: "Studio", node: "node-studio")
        let channels = DeviceToolChannels(macNode: { "node-this-mac" })
        let device = IronPetCore.RemoteDevice(id: "dev-phone", name: "Ada's iPhone", created: Date(), nodeID: "node-phone", kind: .phone)
        let phone = FakePhone()
        let link = attachPhone(channels, device: device, phone: phone)
        let devices = DeviceTools(asker: { "node-this-mac" }, timeout: 0.5, approver: { _, _, _ in true }, targets: {
            [DeviceToolTarget(id: "node-studio", name: "Studio", remote: studio)]
                + channels.reachable.map { DeviceToolTarget(id: $0.id, name: $0.name, remote: ChannelDeviceRemote(channels: channels, device: $0)) }
        })
        let first = names(await rpc(devices, "tools/list"))
        XCTAssertTrue(first.contains("ada_s_iphone__calendar_events"))

        studio.up = false
        channels.detach(link)
        let after = names(await rpc(devices, "tools/list"))
        XCTAssertFalse(after.contains("studio__files_read"))
        XCTAssertFalse(after.contains("ada_s_iphone__calendar_events"))

        for tool in ["studio__files_read", "ada_s_iphone__calendar_events"] {
            let answer = await rpc(devices, "tools/call", ["name": tool])
            XCTAssertEqual(answer["isError"] as? Bool, true)
            XCTAssertTrue(text(answer).contains("not reachable"), text(answer))
            XCTAssertTrue(text(answer).contains("nothing is queued"))
        }

        studio.up = true
        _ = attachPhone(channels, device: device, phone: phone)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(studio.ran.isEmpty, "the call made while the Mac was away never ran")
        XCTAssertEqual(phone.calendarCalls, 0)
        let back = names(await rpc(devices, "tools/list"))
        XCTAssertTrue(back.contains("studio__files_read"), "the tool is back with the device")
    }

    func testBackgroundJobGetsNoDeviceTools() async throws {
        let studio = FakeMac(name: "Studio", node: "node-studio")
        let devices = DeviceTools(asker: { nil }, approver: { _, _, _ in true }, targets: { [DeviceToolTarget(id: "node-studio", name: "Studio", remote: studio)] })
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let answer = await MCPEndpoint.handle(body, automations: nil, tasks: nil, jobScope: true, devices: devices)
        let result = ((try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
        XCTAssertFalse(names(result).contains("studio__files_read"))
    }

    /// A Mac that answers `shell_run` like `RemoteTools`, or fails after the call went out.
    private final class ShellMac: DeviceToolRemote, @unchecked Sendable {
        private let lock = NSLock()
        private var _arguments: [[String: Any]] = []
        var failure: Error?
        var arguments: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _arguments }

        func list() async throws -> DeviceToolList {
            DeviceToolList(name: "Mini", node: "node-mini", tools: [RemoteTool(name: "shell_run", description: "Runs a command."), RemoteTool(name: "shell_output", description: "Reads.")])
        }

        func call(_ name: String, arguments: [String: Any], agent: String?) async throws -> RemoteToolOutcome {
            lock.lock(); _arguments.append(arguments); lock.unlock()
            if let failure { throw failure }
            return .finished(RemoteToolResult(text: "Exit code 0.\nstdout:\nclean", isError: false), run: nil)
        }

        func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome { throw ClientError.invalidResponse }
    }

    /// S2: a shell_run on the other Mac reaches the agent, and the tool row names that Mac.
    func testShellRunOnAnotherMacReachesTheAgentAndNamesThatMac() async throws {
        let mini = ShellMac()
        let devices = DeviceTools(asker: { "node-this-mac" }, approver: { _, _, _ in false }, targets: { [DeviceToolTarget(id: "node-mini", name: "Mini", remote: mini)] })
        _ = await devices.list()
        let outcome = await devices.call("mini__shell_run", arguments: ["command": "git status"], agent: nil)
        XCTAssertEqual(outcome.result["isError"] as? Bool, false)
        let text = ((outcome.result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(text.contains("clean"), text)
        XCTAssertEqual(outcome.run?.name, "shell_run")
        XCTAssertEqual(outcome.run?.ranNode, "node-mini")
        XCTAssertEqual(outcome.run?.askedNode, "node-this-mac")
    }

    /// S5: DeviceTools adds a run id, keeps one the agent set, and names the id when the connection drops after the call.
    func testAShellRunGetsARunIdAndATransportFailureTellsTheAgentToReadItInsteadOfRunningItAgain() async throws {
        let mini = ShellMac()
        let devices = DeviceTools(asker: { "node-this-mac" }, approver: { _, _, _ in false }, targets: { [DeviceToolTarget(id: "node-mini", name: "Mini", remote: mini)] })
        _ = await devices.list()
        _ = await devices.call("mini__shell_run", arguments: ["command": "echo hi"], agent: nil)
        let id = try XCTUnwrap(mini.arguments.last?["run_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(id, id.lowercased())
        _ = await devices.call("mini__shell_run", arguments: ["command": "echo hi", "run_id": "mine"], agent: nil)
        XCTAssertEqual(mini.arguments.last?["run_id"] as? String, "mine")

        for failure in [ClientError.timedOut, ClientError.transport("offline")] {
            mini.failure = failure
            let outcome = await devices.call("mini__shell_run", arguments: ["command": "echo hi"], agent: nil)
            XCTAssertEqual(outcome.result["isError"] as? Bool, true)
            let text = ((outcome.result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            let sent = try XCTUnwrap(mini.arguments.last?["run_id"] as? String)
            XCTAssertTrue(text.contains(sent), text)
            XCTAssertTrue(text.contains("mini__shell_output"), text)
            XCTAssertTrue(text.contains("Do not run it again"), text)
        }
        // Another tool keeps the message it always had.
        let other = await devices.call("mini__shell_output", arguments: ["id": "x"], agent: nil)
        let otherText = ((other.result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(otherText.contains("not reachable"), otherText)
    }
}
