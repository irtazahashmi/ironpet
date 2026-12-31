import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// Sync step 5f (#716): the Macs and the phone use each other's tools.
///
/// Studio and Laptop are Macs, each with its own listener, database, folder and Desktop control. Ada's iPhone has no listener. The
/// Laptop's agent calls Studio over Studio's routes and the phone over the phone's tool channel (`DeviceTools`).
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

    // MARK: S4

    func testS4AMacThatIsOffIsNotReachableNothingIsQueuedAndNothingRunsWhenItComesBack() async throws {
        let ref = try await sendRef(studio, token: studio.phoneToken)
        let ax = studio.ax
        let agent = laptopAgent()
        let before = await agent.devices.list()
        XCTAssertTrue(before.unreachable.isEmpty)

        await studio.harness.stop()

        // The Laptop's agent finds Studio not reachable and queues nothing.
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

        // A file outside the Mac's folders: the file tool refuses for the other Mac.
        let macRead = await agent.devices.call("studio__files_read", arguments: ["path": outside.path], agent: nil)
        XCTAssertTrue(isError(macRead))
        XCTAssertFalse(text(macRead).contains("private"))

        // Desktop control off on Studio: the same words Studio's own agent gets, to the other Mac.
        studio.desktopEnabled = false
        let args: [String: Any] = ["app": "com.example.notes"]
        let expected = try await own(studio, "desktop_snapshot", args)
        XCTAssertFalse(expected.isEmpty)
        let macSnapshot = await agent.devices.call("studio__desktop_snapshot", arguments: args, agent: nil)
        XCTAssertTrue(isError(macSnapshot))
        XCTAssertEqual(text(macSnapshot), expected)
        XCTAssertTrue(studio.ax.performed.isEmpty)
        XCTAssertTrue(agent.asked.all.isEmpty, "a refusal asks nobody")
    }
}
