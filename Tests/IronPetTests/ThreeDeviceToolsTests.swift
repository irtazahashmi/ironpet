import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// Sync step 5f (#716): three paired devices use each other's tools, one test per scenario S1 to S6 of #698.
///
/// Studio and Laptop are Macs, each with its own listener, database, folder and Desktop control. Ada's iPhone has no listener: it
/// calls the Macs with its token (`MacTools`), and the Laptop's agent calls Studio over Studio's routes and the phone over the phone's
/// tool channel (`DeviceTools`).
@MainActor
final class ThreeDeviceToolsTests: XCTestCase {
    private final class Mac {
        let harness: RemoteServerHarness
        let project: URL
        let ax: FakeAX
        var desktopEnabled = true
        var phoneToken = ""
        var laptopToken = ""
        let name: String

        var node: String { NodeIdentity.nodeID(in: harness.database) ?? "" }

        @MainActor
        init(_ name: String, base: URL) throws {
            self.name = name
            project = base.appendingPathComponent(name).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let chat = ChatSession(restore: false, speech: SpeechPlayer())
            chat.workspace = project
            harness = RemoteServerHarness(chat: chat)
            let send = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])
            ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft"), [FakeEl(AXNode(role: "Group"), [send])]))
        }
    }

    private var studio: Mac!
    private var laptop: Mac!
    private let phoneNode = NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let laptopNode = NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")

    /// Records each question the user is asked and what the Mac had done at that moment.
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

    /// The phone side of a tool channel: it lists a calendar tool and answers each call with two events.
    private final class FakePhone: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calendarCalls: Int { lock.lock(); defer { lock.unlock() }; return count }
        func called() { lock.lock(); count += 1; lock.unlock() }
    }

    override func setUp() async throws {
        TestMemory.isolate()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-three-devices-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        studio = try Mac("studio", base: base)
        laptop = try Mac("laptop", base: base)
        for mac in [studio!, laptop!] {
            var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
            deps.ax = mac.ax
            deps.enabled = { [unowned mac] in mac.desktopEnabled }
            deps.approve = { _ in XCTFail("\(mac.name)'s own approval was used for a call from another device"); return true }
            mac.harness.api.attach(desktop: DesktopService(deps))
            try await mac.harness.start()
            mac.phoneToken = try await mac.harness.pairDevice(name: "Ada's iPhone", extra: ["node_id": phoneNode, "device_kind": "phone"]).token
        }
        // The Laptop's agent is paired with Studio as a Mac.
        studio.laptopToken = try await studio.harness.pairDevice(name: "Laptop", extra: ["node_id": laptopNode, "device_kind": "mac"]).token
    }

    override func tearDown() async throws {
        await studio.harness.stop()
        await laptop.harness.stop()
    }

    // MARK: Helpers

    private func endpoint(_ mac: Mac) -> ServerEndpoint { ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(mac.harness.port)")!) }

    /// The phone's agent tools for both Macs, as `StandaloneAgentModel.perform` loads them.
    private func phoneTools(approver: any MacToolApprover = Approver(allow: true, performedSoFar: { 0 })) async -> MacTools {
        await MacTools.load([
            MacToolTarget(deviceID: "studio", name: "Studio", remote: IronPetClient(endpoint: endpoint(studio), token: studio.phoneToken)),
            MacToolTarget(deviceID: "laptop", name: "Laptop", remote: IronPetClient(endpoint: endpoint(laptop), token: laptop.phoneToken)),
        ], approver: approver, timeout: 3)
    }

    private func tool(_ tools: MacTools, mac: Mac, suffix: String) throws -> any AgentTool {
        let name = try XCTUnwrap(tools.tools.first { tools.run(forToolNamed: $0.name)?.ranNode == mac.node && $0.name.hasSuffix("__\(suffix)") }?.name,
                                 "no \(suffix) tool for \(mac.name)")
        return try XCTUnwrap(tools.tools.first { $0.name == name })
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

    private struct LaptopAgent {
        let devices: DeviceTools
        let channels: DeviceToolChannels
        let phone: FakePhone
        let link: UUID
        /// Every question the Laptop's user was asked: the title and the device it runs on.
        let asked: AskedLog
    }

    private final class AskedLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(title: String, runsOn: String)] = []
        private var counts: [Int] = []
        var all: [(title: String, runsOn: String)] { lock.lock(); defer { lock.unlock() }; return items }
        var performedWhenAsked: [Int] { lock.lock(); defer { lock.unlock() }; return counts }
        func record(_ title: String, _ runsOn: String, performed: Int) { lock.lock(); items.append((title, runsOn)); counts.append(performed); lock.unlock() }
    }

    /// The Laptop's agent with Studio (over its routes) and the phone (over its channel) as the other devices.
    private func laptopAgent(allow: Bool = true) -> LaptopAgent {
        let channels = DeviceToolChannels(macNode: { [laptopNode] in laptopNode })
        let phoneDevice = IronPetCore.RemoteDevice(id: "dev-phone", name: "Ada's iPhone", created: Date(), nodeID: phoneNode, kind: .phone)
        let phone = FakePhone()
        let link = attachPhone(channels, device: phoneDevice, phone: phone)
        let asked = AskedLog()
        let studioAx = studio.ax
        let client = IronPetClient(endpoint: endpoint(studio), token: studio.laptopToken)
        let devices = DeviceTools(asker: { [laptopNode] in laptopNode }, timeout: 1, approver: { title, _, runsOn in
            asked.record(title, runsOn, performed: studioAx.performed.count)
            return allow
        }, targets: {
            [DeviceToolTarget(id: "studio", name: "Studio", remote: MacDeviceRemote(client: client, pairedName: "Studio"))]
                + channels.reachable.map { DeviceToolTarget(id: $0.id, name: $0.name, remote: ChannelDeviceRemote(channels: channels, device: $0)) }
        })
        return LaptopAgent(devices: devices, channels: channels, phone: phone, link: link, asked: asked)
    }

    private func text(_ outcome: DeviceTools.Outcome) -> String {
        ((outcome.result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    private func isError(_ outcome: DeviceTools.Outcome) -> Bool { outcome.result["isError"] as? Bool ?? false }

    /// The ref of Studio's Send button, from a snapshot the phone asks for.
    private func sendRef(_ mac: Mac, token: String) async throws -> String {
        let reply = try await mac.harness.request("POST", "/v1/tools/call", token: token, body: ["name": "desktop_snapshot", "arguments": ["app": "com.example.notes"]])
        let result = reply.json["result"] as? [String: Any]
        let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let value = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let outline = try XCTUnwrap(value["outline"] as? String)
        let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("button \"Send\"") }, outline)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    /// What a Mac's own agent gets for the same call through the MCP endpoint.
    private func own(_ mac: Mac, _ name: String, _ arguments: [String: Any]) async throws -> String {
        let api = mac.harness.api
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        let answer = await MCPEndpoint.handle(
            try JSONSerialization.data(withJSONObject: message), automations: api.automations, tasks: api.tasks, screen: api.screen,
            desktop: api.desktop, memory: api.memory, assistant: api.assistant, jobScope: false, notifications: api.notifications,
            records: api.records, agentRecords: api.agentRecords, chat: api.chat, dashboards: api.dashboards, journal: api.journal)
        let result = ((try JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["result"] as? [String: Any]
        return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    }

    // MARK: S1

    func testS1ThePhoneAgentReadsAFileOnAMacAndTheAnswerHasItsText() async throws {
        try "the plan is a lighthouse\n".write(to: studio.project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try "the plan is a harbor\n".write(to: laptop.project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let tools = await phoneTools()
        XCTAssertTrue(tools.unreachable.isEmpty)

        let onStudio = try tool(tools, mac: studio, suffix: "files_read")
        let onLaptop = try tool(tools, mac: laptop, suffix: "files_read")
        XCTAssertNotEqual(onStudio.name, onLaptop.name, "two Macs, two tool names")
        let fromStudio = try await onStudio.run(["path": studio.project.appendingPathComponent("notes.txt").path])
        XCTAssertEqual(fromStudio, "the plan is a lighthouse\n", "the answer holds the file's text")
        let fromLaptop = try await onLaptop.run(["path": laptop.project.appendingPathComponent("notes.txt").path])
        XCTAssertEqual(fromLaptop, "the plan is a harbor\n")
    }

    // MARK: S2

    func testS2TheMacAgentAsksForTodaysEventsOnThePhoneCalendarAndGetsThem() async throws {
        let agent = laptopAgent()
        let listing = await agent.devices.list()
        let names = listing.tools.compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("ada_s_iphone__calendar_events"), "\(names)")
        XCTAssertTrue(names.contains { $0.hasSuffix("__files_read") }, "Studio's tools are listed too: \(names)")
        XCTAssertTrue(listing.unreachable.isEmpty)

        let outcome = await agent.devices.call("ada_s_iphone__calendar_events", arguments: ["day": "today"], agent: nil)
        XCTAssertFalse(isError(outcome))
        XCTAssertEqual(text(outcome), "09:00 Dentist, 14:00 Review", "the Mac's answer lists the events")
        XCTAssertEqual(agent.phone.calendarCalls, 1, "the phone ran it")
        XCTAssertEqual(outcome.run?.ranNode, phoneNode)
    }

    // MARK: S3

    func testS3AnApprovalForAMacToolShowsOnThePhoneNamesTheMacAndRunsOnlyAfterAllow() async throws {
        let ref = try await sendRef(studio, token: studio.phoneToken)
        let ax = studio.ax
        let denied = Approver(allow: false, performedSoFar: { ax.performed.count })
        let declined = try await phoneTools(approver: denied)
        let press = try tool(declined, mac: studio, suffix: "desktop_press")
        do {
            _ = try await press.run(["ref": ref])
            XCTFail("a declined call must fail")
        } catch {}
        XCTAssertEqual(denied.runsOn.count, 1, "the phone was asked")
        XCTAssertTrue(ax.performed.isEmpty, "a decline runs nothing")

        let allowed = Approver(allow: true, performedSoFar: { ax.performed.count })
        let tools = await phoneTools(approver: allowed)
        let pressAgain = try tool(tools, mac: studio, suffix: "desktop_press")
        _ = try await pressAgain.run(["ref": ref])
        XCTAssertEqual(allowed.runsOn.count, 1)
        XCTAssertEqual(allowed.runsOn.first, tools.macName(forToolNamed: pressAgain.name), "Runs on is the Mac's own name")
        XCTAssertEqual(allowed.performedWhenAsked, [0], "nothing ran before the phone answered")
        XCTAssertEqual(ax.performed.count, 1, "it ran once, after Allow")
        XCTAssertTrue(laptop.ax.performed.isEmpty, "the other Mac ran nothing")
    }

    // MARK: S4

    func testS4AMacThatIsOffIsNotReachableNothingIsQueuedAndNothingRunsWhenItComesBack() async throws {
        let ref = try await sendRef(studio, token: studio.phoneToken)
        let ax = studio.ax
        let tools = await phoneTools(approver: Approver(allow: true, performedSoFar: { ax.performed.count }))
        let press = try tool(tools, mac: studio, suffix: "desktop_press")
        let agent = laptopAgent()
        let before = await agent.devices.list()
        XCTAssertTrue(before.unreachable.isEmpty)

        await studio.harness.stop()

        // A request that starts now: the phone's agent loses Studio's tools and keeps the other Mac's, and is told so.
        let off = await phoneTools()
        XCTAssertEqual(off.unreachable, ["Studio"])
        XCTAssertFalse(off.tools.isEmpty, "the Mac that is on keeps its tools")
        XCTAssertTrue(off.promptNote?.contains("not reachable") == true)
        XCTAssertTrue(off.promptNote?.contains("did not queue") == true)
        // A call with the list it already had fails at once.
        do {
            _ = try await press.run(["ref": ref])
            XCTFail("a call to a Mac that is off must fail")
        } catch {
            XCTAssertTrue("\(error)".contains("not reachable") && "\(error)".contains("nothing is queued"), "\(error)")
        }
        // The Laptop's agent sees the same.
        let during = await agent.devices.list()
        XCTAssertEqual(during.unreachable, ["Studio"])
        let refused = await agent.devices.call("studio__desktop_press", arguments: ["ref": ref], agent: nil)
        XCTAssertTrue(isError(refused))
        XCTAssertTrue(text(refused).contains("not reachable"), text(refused))

        try await studio.harness.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(ax.performed.isEmpty, "nothing ran when the Mac came back")
        XCTAssertTrue(agent.asked.all.isEmpty, "nobody was asked about a call that never reached the Mac")
    }

    // MARK: S5

    func testS5AToolTheMacsRulesForbidIsRefusedForOtherDevicesAsForItsOwnAgent() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).txt")
        try "private".write(to: outside, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let agent = laptopAgent()
        _ = await agent.devices.list()
        let tools = await phoneTools()

        // A file outside the Mac's folders: the file tool refuses for the phone and for the other Mac.
        let phoneRead = try tool(tools, mac: studio, suffix: "files_read")
        do {
            let leaked = try await phoneRead.run(["path": outside.path])
            XCTFail("the phone read a file outside the folders: \(leaked)")
        } catch {
            XCTAssertFalse("\(error)".contains("private"))
        }
        let macRead = await agent.devices.call("studio__files_read", arguments: ["path": outside.path], agent: nil)
        XCTAssertTrue(isError(macRead))
        XCTAssertFalse(text(macRead).contains("private"))

        // Desktop control off on Studio: the same words Studio's own agent gets, to the phone and to the other Mac.
        studio.desktopEnabled = false
        let args: [String: Any] = ["app": "com.example.notes"]
        let expected = try await own(studio, "desktop_snapshot", args)
        XCTAssertFalse(expected.isEmpty)
        let phoneSnapshot = try tool(tools, mac: studio, suffix: "desktop_snapshot")
        do {
            _ = try await phoneSnapshot.run(args)
            XCTFail("the phone used a tool the Mac's switch forbids")
        } catch {
            XCTAssertTrue("\(error)".contains(expected), "\(error) vs \(expected)")
        }
        let macSnapshot = await agent.devices.call("studio__desktop_snapshot", arguments: args, agent: nil)
        XCTAssertTrue(isError(macSnapshot))
        XCTAssertEqual(text(macSnapshot), expected)
        XCTAssertTrue(studio.ax.performed.isEmpty)
        XCTAssertTrue(agent.asked.all.isEmpty, "a refusal asks nobody")
    }

    // MARK: S6

    func testS6WithThreeDevicesTheSessionShowsWhichDeviceRanTheCall() async throws {
        try "from studio\n".write(to: studio.project.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let agent = laptopAgent()
        _ = await agent.devices.list()
        let onStudio = await agent.devices.call("studio__files_read", arguments: ["path": studio.project.appendingPathComponent("a.txt").path], agent: nil)
        let onPhone = await agent.devices.call("ada_s_iphone__calendar_events", arguments: [:], agent: nil)
        XCTAssertFalse(isError(onStudio), text(onStudio))
        XCTAssertFalse(isError(onPhone), text(onPhone))
        XCTAssertEqual(text(onStudio), "from studio\n")

        // Each tool row of the Laptop's session records the Laptop as the asker and the device that ran the call.
        XCTAssertEqual(onStudio.run?.ranNode, studio.node)
        XCTAssertEqual(onPhone.run?.ranNode, phoneNode)
        XCTAssertEqual(agent.devices.ranNode(forToolNamed: "mcp__ironpet__studio__files_read"), studio.node)
        XCTAssertEqual(agent.devices.ranNode(forToolNamed: "mcp__ironpet__ada_s_iphone__calendar_events"), phoneNode)

        // And the session names the device. The Laptop owns the session, so a row that ran elsewhere reads "Ran on <name>".
        let devices = SessionDevices(thisNode: laptopNode, thisName: "Laptop", devices: [], peers: [], tokens: [],
                                     named: [SyncedDevice(node: studio.node, name: "Studio", kind: .mac), SyncedDevice(node: phoneNode, name: "Ada's iPhone", kind: .phone)],
                                     now: Date())
        XCTAssertEqual(devices.ranOn(onStudio.run, sessionOwner: nil), "Ran on Studio")
        XCTAssertEqual(devices.ranOn(onPhone.run, sessionOwner: nil), "Ran on Ada's iPhone")
        XCTAssertNil(devices.ranOn(ToolRun(name: "Bash", ranNode: laptopNode), sessionOwner: nil), "a call on the session's own device shows no label")

        // The phone's own session does the same for a tool of the Laptop: its row reads "Ran on Laptop".
        let tools = await phoneTools()
        let name = try XCTUnwrap(tools.tools.first { tools.run(forToolNamed: $0.name)?.ranNode == laptop.node }?.name)
        XCTAssertEqual(tools.run(forToolNamed: name)?.ranNode, laptop.node)
        let phoneView = SessionDevices(thisNode: phoneNode, thisName: "Ada's iPhone", devices: [], peers: [], tokens: [],
                                       named: [SyncedDevice(node: laptop.node, name: "Laptop", kind: .mac)], now: Date())
        XCTAssertEqual(phoneView.ranOn(tools.run(forToolNamed: name), sessionOwner: nil), "Ran on Laptop")
    }
}
