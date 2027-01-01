import XCTest
import IronPetKit
@testable import IronPetCore

/// Automations that run their commands on a paired desktop app: the shell action, a script's state when the device is offline, the
/// agent's `device` checks and the details a client shows.
@MainActor
final class AutomationDeviceTests: AutomationTestCase {
    private let desk = IronPetCore.RemoteDevice(id: "dev-desk", name: "Office PC", created: Date(), kind: .windows)
    private let phone = IronPetCore.RemoteDevice(id: "dev-phone", name: "iPhone", created: Date(), nodeID: "node_phone1", kind: .phone)

    private func shellJob(device: String? = "dev-desk", createdBy: String = "user") -> Automation {
        Automation(id: "feeder", name: "Feeder", trigger: .init(type: "interval", minutes: 5, clock: "wall"),
                   action: .init(type: "shell", command: "gh pr list"), createdBy: createdBy, device: device)
    }

    private func withRunner(_ rig: Rig, devices: [IronPetCore.RemoteDevice]) -> DeviceToolChannels {
        let channels = DeviceToolChannels(macNode: { "node_server" })
        rig.service.deviceCommands = DeviceCommands(channels: { channels }, devices: { devices })
        return channels
    }

    // MARK: S3

    func testAShellActionWithADeviceRunsItsCommandThereAndLogsTheDevicesResult() async {
        let rig = makeRig([shellJob()])
        var sent: [(String, String)] = []
        var localRuns = 0
        rig.service.runShell = { _, _ in localRuns += 1; return CommandResult(code: 0) }
        rig.service.runDeviceShell = { device, command, _, automation in
            sent.append((device, command))
            XCTAssertEqual(automation, "feeder")
            return DeviceCommandResult(result: CommandResult(code: 2, stdout: "boom\n"), device: "Office PC")
        }
        _ = await rig.service.call("run_now", ["id": "feeder"], by: "user")
        await until("the run is logged") { !rig.service.history("feeder", limit: 1).isEmpty }
        XCTAssertEqual(sent.map(\.0), ["dev-desk"])
        XCTAssertEqual(sent.map(\.1), ["gh pr list"])
        XCTAssertEqual(localRuns, 0)
        let last = rig.service.history("feeder", limit: 1).first
        XCTAssertEqual(last?["outcome"], "failed")
        XCTAssertTrue(last?["output"]?.contains("exit 2") == true, last?["output"] ?? "")
    }

    func testAShellActionWithoutADeviceStaysLocal() async {
        let rig = makeRig([shellJob(device: nil)])
        var deviceRuns = 0
        rig.service.runDeviceShell = { _, _, _, _ in deviceRuns += 1; return .failure("no") }
        _ = await rig.service.call("run_now", ["id": "feeder"], by: "user")
        await until("the run is logged") { !rig.service.history("feeder", limit: 1).isEmpty }
        XCTAssertEqual(deviceRuns, 0)
    }

    // MARK: S4

    func testAnOfflineDeviceInAScriptKeepsTheScriptsReturnedState() async throws {
        let script = Automation(id: "feeder", name: "Feeder",
                                trigger: .init(type: "script", minutes: 1, script: """
                                    function poll(state) {
                                      const r = sh('gh pr list', {device: true});
                                      return { state: { data: r.offline ? (state ? state.data : null) : r.stdout, offline: !!r.offline } };
                                    }
                                    """), action: .init(type: "none"), createdBy: "user", device: "dev-desk")
        let rig = makeRig([script])
        var online = true
        rig.engine.runDevice = { _, _, _, _ in
            online ? DeviceCommandResult(result: CommandResult(code: 0, stdout: "PR 1"), device: "Office PC")
                   : .failure("device offline: Office PC has no open connection", device: "Office PC", offline: true)
        }
        await rig.engine.pollNow("feeder")
        XCTAssertEqual(rig.engine.state.scriptState("feeder"), #"{"data":"PR 1","offline":false}"#)
        online = false
        await rig.engine.pollNow("feeder")
        XCTAssertEqual(rig.engine.state.scriptState("feeder"), #"{"data":"PR 1","offline":true}"#, "the last data is kept")
    }

    // MARK: S7

    func testAnAgentMayOnlyNameAPairedDesktopAppOfThisServer() async {
        let rig = makeRig()
        _ = withRunner(rig, devices: [desk, phone])
        let script = "function poll(state) { return {}; }"
        func create(_ device: String?) async -> Result<Any, AutomationError> {
            var args: [String: Any] = ["name": "Feeder", "trigger": ["type": "script", "minutes": 5, "script": script]]
            if let device { args["device"] = device }
            return await rig.service.call("create", args, by: "agent:mcp")
        }
        if case .success = await create("dev-phone") { XCTFail("a phone is refused") }
        if case .failure(let error) = await create("dev-nope") {
            XCTAssertTrue(error.message.contains("Office PC (dev-desk)"), error.message)
            XCTAssertFalse(error.message.contains("iPhone"), error.message)
        } else { XCTFail("an unknown id is refused") }
        if case .failure(let error) = await create("dev-desk") { XCTFail(error.message) }
        XCTAssertEqual(rig.store.automations.first?.device, "dev-desk")
    }

    func testAnAutomationAnotherMacHostsAcceptsAnIdThisServerDoesNotKnow() async throws {
        SyncFiles.shared = SyncFiles(database: try Database(path: nil, migrations: AppMigrations.all))
        defer { SyncFiles.shared = nil }
        let other = Automation(id: "feeder", name: "Feeder", trigger: .init(type: "interval", minutes: 5, clock: "wall"),
                               action: .init(type: "shell", command: "gh pr list"), createdBy: "agent:mcp", host: "node_aaaa1111bbbb2222")
        let rig = makeRig([other])
        _ = withRunner(rig, devices: [desk])
        if case .failure(let error) = await rig.service.call("update", ["id": "feeder", "changes": ["device": "dev-elsewhere"]], by: "agent:mcp") { XCTFail(error.message) }
        XCTAssertEqual(rig.store.automations.first?.device, "dev-elsewhere")
    }

    func testAnUpdateThatSetsTheDeviceIsCheckedToo() async throws {
        let rig = makeRig([shellJob(device: nil, createdBy: "agent:mcp")])
        _ = withRunner(rig, devices: [desk, phone])
        if case .success = await rig.service.call("update", ["id": "feeder", "changes": ["device": "dev-phone"]], by: "agent:mcp") { XCTFail("a phone is refused") }
        XCTAssertNil(rig.store.automations.first?.device)
        if case .failure(let error) = await rig.service.call("update", ["id": "feeder", "changes": ["device": "dev-desk"]], by: "agent:mcp") { XCTFail(error.message) }
        XCTAssertEqual(rig.store.automations.first?.device, "dev-desk")
    }

    // MARK: S8

    func testSettingTheDeviceOfAnApprovedAgentAutomationWaitsForApproveAgain() async throws {
        let rig = makeRig([shellJob(device: nil, createdBy: "agent:mcp")])
        _ = withRunner(rig, devices: [desk])
        let original = try XCTUnwrap(rig.store.automations.first)
        rig.service.approve("feeder")
        XCTAssertFalse(rig.service.needsApproval(original))
        _ = await rig.service.call("update", ["id": "feeder", "changes": ["device": "dev-desk"]], by: "agent:mcp")
        let changed = try XCTUnwrap(rig.store.automations.first)
        XCTAssertTrue(rig.service.needsApproval(changed))
    }

    // MARK: S9

    func testTheSummaryAndDetailCarryTheDeviceAndItsName() {
        let rig = makeRig([shellJob(), shellJob(device: nil).with(id: "local")])
        _ = withRunner(rig, devices: [desk])
        let summary = rig.service.summary(rig.store.automations[0])
        XCTAssertEqual(summary["device"] as? String, "dev-desk")
        XCTAssertEqual(summary["deviceName"] as? String, "Office PC")
        XCTAssertNil(rig.service.summary(rig.store.automations[1])["device"])
        XCTAssertEqual(rig.service.detail(rig.store.automations[0])["device"] as? String, "dev-desk")
    }

    func testTheStatusAndTheRemoteWireCarryTheDevice() throws {
        let rig = makeRig([shellJob()])
        _ = withRunner(rig, devices: [desk])
        let status = try AutomationsAPI(service: rig.service).status("feeder")
        XCTAssertEqual(status.device, "dev-desk")
        XCTAssertEqual(status.deviceName, "Office PC")
        let wire = RemoteAutomation(id: "feeder", name: "Feeder", device: "dev-desk", deviceName: "Office PC")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        XCTAssertEqual(object["device"] as? String, "dev-desk")
        XCTAssertEqual(object["device_name"] as? String, "Office PC")
        let old = try JSONDecoder().decode(RemoteAutomation.self, from: Data(#"{"id":"a","name":"A","enabled":true,"trigger":"","trigger_type":"daily","action":"bubble","created_by":"user"}"#.utf8))
        XCTAssertNil(old.device)
    }
}

private extension Automation {
    func with(id: String) -> Automation {
        var copy = self
        copy = Automation(id: id, name: name, trigger: trigger, action: action, createdBy: createdBy, device: device)
        return copy
    }
}
