import XCTest
import IronPetKit
@testable import IronPetCore

/// Commands an automation runs on a paired desktop app through its tool channel (`shell_exec`): the runner, the `sh` option of a
/// script, the agent's `device` checks and the approval of a changed device.
@MainActor
final class DeviceCommandsTests: XCTestCase {
    /// A desktop app on the other end of a channel. It answers `list` and a `shell_exec` call as its script says.
    @MainActor
    private final class FakeApp {
        enum Mode { case answer(String, isError: Bool), unknownTool, silent }

        let channels: DeviceToolChannels
        let device: IronPetCore.RemoteDevice
        var mode: Mode
        var answersList = true
        var frames: [[String: Any]] = []
        var link: UUID?

        init(_ channels: DeviceToolChannels, device: IronPetCore.RemoteDevice, mode: Mode) {
            self.channels = channels; self.device = device; self.mode = mode
        }

        var calls: [[String: Any]] { frames.filter { $0["kind"] as? String == PhoneToolWire.call } }

        func attach() {
            link = channels.attach(device: device, send: { [self] text in handle(text) })
        }

        private func handle(_ text: String) {
            guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { return }
            frames.append(frame)
            var reply: [String: Any]
            switch frame["kind"] as? String {
            case PhoneToolWire.list:
                guard answersList else { return }
                reply = ["kind": PhoneToolWire.listResult, "id": id, "tools": [[String: Any]]()]
            case PhoneToolWire.call:
                switch mode {
                case .silent: return
                case .unknownTool: reply = ["kind": PhoneToolWire.error, "id": id, "code": "unknown_tool", "message": "no such tool"]
                case .answer(let text, let isError): reply = ["kind": PhoneToolWire.callResult, "id": id, "result": ["content": [["type": "text", "text": text]], "isError": isError]]
                }
            default: return
            }
            let encoded = PhoneToolWire.encode(reply)
            let link = link
            Task { @MainActor [channels] in if let link { channels.receive(encoded, link: link) } }
        }
    }

    private func desktop(_ id: String = "dev-desk", _ name: String = "Office PC") -> IronPetCore.RemoteDevice {
        IronPetCore.RemoteDevice(id: id, name: name, created: Date(), kind: .windows)
    }

    private let phone = IronPetCore.RemoteDevice(id: "dev-phone", name: "iPhone", created: Date(), nodeID: "node_phone1", kind: .phone)

    private struct Rig {
        let channels: DeviceToolChannels
        let commands: DeviceCommands
    }

    private func rig(_ devices: [IronPetCore.RemoteDevice], probe: TimeInterval = 5) -> Rig {
        let channels = DeviceToolChannels(macNode: { "node_server" }, serverName: { "Studio server" })
        return Rig(channels: channels, commands: DeviceCommands(channels: { channels }, devices: { devices }, probeTimeout: probe))
    }

    private let shellAnswer = #"{"code":3,"signal":null,"stdout":"hi\n","stderr":"err\n","timedOut":false,"truncated":false}"#

    // MARK: S1

    func testACommandRunsOnTheDeviceAndComesBackLikeALocalOne() async throws {
        let rig = rig([desktop()])
        let app = FakeApp(rig.channels, device: desktop(), mode: .answer(shellAnswer, isError: false))
        app.attach()
        let result = await rig.commands.run(deviceID: "dev-desk", command: "echo hi; echo err >&2; exit 3", timeout: 30, automation: "feeder")
        XCTAssertEqual(result.result, CommandResult(code: 3, stdout: "hi\n", stderr: "err\n", truncated: false, timedOut: false))
        XCTAssertEqual(result.device, "Office PC")
        XCTAssertFalse(result.offline)
        let call = try XCTUnwrap(app.calls.first)
        XCTAssertEqual(call["name"] as? String, "shell_exec")
        XCTAssertEqual(call["agent"] as? String, "automation:feeder")
        let arguments = try XCTUnwrap(call["arguments"] as? [String: Any])
        XCTAssertEqual(arguments["command"] as? String, "echo hi; echo err >&2; exit 3")
        XCTAssertEqual(arguments["timeout_seconds"] as? Int, 30)
    }

    func testTheDeviceTimeoutNeverPassesFiftyFiveSeconds() async throws {
        let rig = rig([desktop()])
        let app = FakeApp(rig.channels, device: desktop(), mode: .answer(shellAnswer, isError: false))
        app.attach()
        _ = await rig.commands.run(deviceID: "dev-desk", command: "x", timeout: 600, automation: "a")
        XCTAssertEqual((app.calls.first?["arguments"] as? [String: Any])?["timeout_seconds"] as? Int, 55)
    }

    // MARK: S4

    func testNoChannelIsOfflineAtOnceAndSendsNothing() async {
        let rig = rig([desktop()])
        let result = await rig.commands.run(deviceID: "dev-desk", command: "x", timeout: 30, automation: "a")
        XCTAssertTrue(result.offline)
        XCTAssertNil(result.result.code)
        XCTAssertTrue(result.result.spawnError?.hasPrefix("device offline: Office PC") == true, result.result.spawnError ?? "")
    }

    func testAChannelThatDoesNotAnswerTheProbeIsOfflineWithinTheProbeTimeAndGetsNoCall() async throws {
        let rig = rig([desktop()], probe: 0.2)
        let app = FakeApp(rig.channels, device: desktop(), mode: .answer(shellAnswer, isError: false))
        app.answersList = false
        app.attach()
        let started = Date()
        let result = await rig.commands.run(deviceID: "dev-desk", command: "x", timeout: 30, automation: "a")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(result.offline)
        XCTAssertNil(result.result.code)
        XCTAssertTrue(result.result.spawnError?.hasPrefix("device offline: Office PC") == true)
        XCTAssertTrue(app.calls.isEmpty, "nothing was sent to the device")
    }

    // MARK: S6

    func testAnAppWithoutShellExecAsksForAnUpdateAndASwitchThatIsOffKeepsTheRefusalText() async {
        let rig = rig([desktop()])
        let app = FakeApp(rig.channels, device: desktop(), mode: .unknownTool)
        app.attach()
        let old = await rig.commands.run(deviceID: "dev-desk", command: "x", timeout: 30, automation: "a")
        XCTAssertTrue(old.result.spawnError?.contains("Update IronPet on Office PC") == true, old.result.spawnError ?? "")
        XCTAssertFalse(old.offline)

        app.mode = .answer("Commands and files is turned off on Office PC, so nothing ran.", isError: true)
        let off = await rig.commands.run(deviceID: "dev-desk", command: "x", timeout: 30, automation: "a")
        XCTAssertEqual(off.result.spawnError, "Commands and files is turned off on Office PC, so nothing ran.")
        XCTAssertFalse(off.offline)
    }

    // MARK: S7

    func testOnlyAPairedDesktopAppIsAUsableDeviceAndARefusalListsThem() async {
        let rig = rig([desktop(), phone])
        XCTAssertNil(rig.commands.refusal("dev-desk"))
        let phoneRefusal = rig.commands.refusal("dev-phone")
        XCTAssertTrue(phoneRefusal?.contains("Office PC (dev-desk)") == true && phoneRefusal?.contains("iPhone (dev-phone)") == false, phoneRefusal ?? "")
        XCTAssertNotNil(rig.commands.refusal("nope"))
        XCTAssertEqual(rig.commands.choices().map(\.id), ["dev-desk"])
    }

    func testAnUnpairedOrPhoneDeviceFailsWithoutSendingAnything() async {
        let rig = rig([desktop(), phone])
        let unknown = await rig.commands.run(deviceID: "nope", command: "x", timeout: 30, automation: "a")
        XCTAssertNotNil(unknown.result.spawnError)
        XCTAssertFalse(unknown.offline)
        let onPhone = await rig.commands.run(deviceID: "dev-phone", command: "x", timeout: 30, automation: "a")
        XCTAssertNotNil(onPhone.result.spawnError)
    }

    // MARK: Validator and approval (S7, S8)

    private func scripted(device: String? = nil) -> Automation {
        Automation(id: "feeder", name: "Feeder", trigger: .init(type: "script", minutes: 5, script: "function poll(state) { return {}; }"),
                   action: .init(type: "none"), createdBy: "agent:ghost", device: device)
    }

    func testDeviceNeedsAScriptOrAShellActionAndASafeId() async {
        XCTAssertEqual(AutomationValidator.validate(scripted(device: "dev-desk")), [])
        let shell = Automation(id: "job", name: "Job", trigger: .init(type: "interval", minutes: 5), action: .init(type: "shell", command: "echo hi"), device: "dev-desk")
        XCTAssertEqual(AutomationValidator.validate(shell), [])
        let bubble = Automation(id: "tea", name: "Tea", trigger: .init(type: "interval", minutes: 45), action: .init(type: "bubble", title: "Tea", body: "Now"), device: "dev-desk")
        XCTAssertTrue(AutomationValidator.validate(bubble).contains { $0.hasPrefix("device only applies") })
        for bad in ["", "has space", "a/b", "x;y"] {
            XCTAssertTrue(AutomationValidator.validate(scripted(device: bad)).contains { $0.hasPrefix("device must be") }, bad)
        }
    }

    func testDeviceSurvivesTheFileAndIsAnAllowedKey() async throws {
        let data = try JSONEncoder().encode(scripted(device: "dev-desk"))
        XCTAssertEqual(try JSONDecoder().decode(Automation.self, from: data).device, "dev-desk")
        XCTAssertNil(try JSONDecoder().decode(Automation.self, from: JSONEncoder().encode(scripted())).device)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let parsed = AutomationValidator.parseOne(object)
        XCTAssertEqual(parsed.1, [])
        XCTAssertEqual(parsed.0?.device, "dev-desk")
    }

    func testChangingTheDeviceChangesTheApprovalTextAndNoDeviceKeepsTheOldOne() async {
        let plain = scripted()
        XCTAssertEqual(plain.riskText, "script:function poll(state) { return {}; }")
        XCTAssertNotEqual(scripted(device: "dev-desk").riskText, plain.riskText)
        XCTAssertNotEqual(scripted(device: "dev-desk").riskText, scripted(device: "dev-other").riskText)
        XCTAssertTrue(scripted(device: "dev-desk").riskText?.hasSuffix("\ndevice:dev-desk") == true)
    }

    // MARK: S9

    func testTheAgentBlockListsPairedDesktopAppsWithTheirConnection() async {
        var devices = SessionDevices(thisNode: "node_server", thisName: "Studio", devices: [desktop(), phone], peers: [], tokens: [], named: [], now: Date())
        XCTAssertTrue(devices.agentBlock.contains("- Office PC (dev-desk), not connected"), devices.agentBlock)
        XCTAssertFalse(devices.agentBlock.contains("iPhone (dev-phone)"))
        devices = devices.withConnectedDesktops(["dev-desk"])
        XCTAssertTrue(devices.agentBlock.contains("- Office PC (dev-desk), connected"), devices.agentBlock)
        let none = SessionDevices(thisNode: "node_server", thisName: "Studio", devices: [phone], peers: [], tokens: [], named: [], now: Date())
        XCTAssertFalse(none.agentBlock.contains("desktop apps"))
    }
}
