import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer
@testable import IronPetMacServer

/// What only a Mac window could answer: a desktop app presses Mac-only bubbles, approves and rejects automations and reads the server's
/// folder permissions. It may be the one on the server's computer, or any paired phone or desktop app on another computer. A watch cannot.
@MainActor
final class RemoteDesktopAnswersTests: XCTestCase {
    private struct FakeProbe: ServerPermissionProbe {
        func state(of permission: ServerPermission) -> ServerPermissionState? {
            permission == .documents ? .denied : permission == .downloads ? .notAsked : .granted
        }
    }

    private var h: RemoteServerHarness!
    private var local = "", far = "", phone = "", watch = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]

    override func setUp() async throws {
        TestMemory.isolate()
        h = RemoteServerHarness()
        h.api.attach(capture: CaptureService(store: CaptureFixtures.store(), config: { Config().screenCapture }))
        h.controller.server!.serveFront = true
        try await h.start()
        local = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"]).token
        let remote = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        far = remote.token
        XCTAssertTrue(try XCTUnwrap(h.service.devices.first { $0.id == remote.deviceID }).scopes.isEmpty, "a code gives a desktop app no scope, and it needs none")
        phone = try await h.pairDevice(name: "Phone", headers: network).token
        watch = try h.addWatch()
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, _ token: String, remote: Bool = false) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: method == "GET" ? nil : [:], headers: remote ? network : [:])
    }

    private func watches() -> [(String, String, Bool)] { [("watch", watch, false)] }
    private func desktops() -> [(String, String, Bool)] { [("local desktop", local, false), ("far desktop", far, true), ("far phone", phone, true)] }

    private func bubbles(_ token: String, remote: Bool = false) async throws -> [[String: Any]] {
        let reply = try await call("GET", "/v1/bubbles", token, remote: remote)
        return try XCTUnwrap(reply.json["bubbles"] as? [[String: Any]])
    }

    private func bubble(_ id: String, _ token: String, remote: Bool = false) async throws -> [String: Any] {
        let list = try await bubbles(token, remote: remote)
        return try XCTUnwrap(list.first { $0["id"] as? String == id }, id)
    }

    private func status(_ method: String, _ path: String, _ token: String, remote: Bool = false) async throws -> Int {
        try await call(method, path, token, remote: remote).status
    }

    private func actionID(_ bubble: [String: Any], _ title: String) -> String? {
        (bubble["actions"] as? [[String: Any]])?.first { $0["title"] as? String == title }?["id"] as? String
    }

    // S1

    func testAPairedPhoneOrDesktopAppSeesAndPressesAnAskersButtonsAndAWatchDoesNot() async throws {
        let ask = try await h.askToPair(name: "New phone")
        let bubbleID = Announcer.remotePairingID(ask.id)
        for (name, token, remote) in watches() {
            let bubble = try await bubble(bubbleID, token, remote: remote)
            XCTAssertEqual((bubble["actions"] as? [Any])?.count, 0, name)
            let press = try await call("POST", "/v1/bubbles/\(bubbleID)/actions/allow", token, remote: remote)
            XCTAssertEqual(press.status, 404, name)
        }
        XCTAssertEqual(h.service.devices.count, 4, "nothing paired yet")
        // A paired phone sees the same buttons as a paired desktop app, and not `mac_only`.
        let phoneView = try await bubble(bubbleID, phone, remote: true)
        XCTAssertNotNil(actionID(phoneView, "Allow"))
        XCTAssertNotNil(actionID(phoneView, "Deny"))
        XCTAssertEqual(phoneView["mac_only"] as? Bool, false)
        // The desktop app on another computer answers it.
        let mine = try await bubble(bubbleID, far, remote: true)
        let allow = try XCTUnwrap(actionID(mine, "Allow"))
        XCTAssertNotNil(actionID(mine, "Deny"))
        let pressed = try await call("POST", "/v1/bubbles/\(bubbleID)/actions/\(allow)", far, remote: true)
        XCTAssertEqual(pressed.status, 200)
        XCTAssertEqual(h.service.devices.count, 5, "the phone paired once")
        let again = try await call("POST", "/v1/bubbles/\(bubbleID)/actions/\(allow)", local)
        XCTAssertEqual(again.status, 404, "the bubble is gone after the press")
        let poll = try await h.request("GET", "/v1/pair/\(ask.id)", headers: ["X-Pairing-Secret": ask.secret])
        XCTAssertEqual(poll.json["status"] as? String, "allowed")
        XCTAssertFalse(try XCTUnwrap(poll.json["device_id"] as? String).isEmpty)
        let device = try XCTUnwrap(h.service.devices.first { $0.name == "New phone" })
        XCTAssertTrue(device.scopes.isEmpty, "an allowed phone holds no scope")
    }

    func testAPhonePressesAllowAndAdmitsTheAskerAndReachesThePrivacyCallsWithoutTheScreenScope() async throws {
        let ask = try await h.askToPair(name: "New phone")
        let bubbleID = Announcer.remotePairingID(ask.id)
        let list = try await bubble(bubbleID, phone, remote: true)
        let allow = try XCTUnwrap(actionID(list, "Allow"))
        let pressed = try await call("POST", "/v1/bubbles/\(bubbleID)/actions/\(allow)", phone, remote: true)
        XCTAssertEqual(pressed.status, 200)
        let poll = try await h.request("GET", "/v1/pair/\(ask.id)", headers: ["X-Pairing-Secret": ask.secret])
        XCTAssertEqual(poll.json["status"] as? String, "allowed")
        XCTAssertTrue(try XCTUnwrap(h.service.devices.first { $0.name == "Phone" }).scopes.isEmpty, "no screen scope")
        let patch = try await h.request("PATCH", "/v1/settings", token: phone, body: ["screenCapture": ["enabled": false]], headers: network)
        XCTAssertEqual(patch.status, 200, String(decoding: patch.data, as: UTF8.self))
        let pause = try await h.request("POST", "/v1/screen/pause", token: phone, body: ["minutes": 5], headers: network)
        XCTAssertEqual(pause.status, 200, String(decoding: pause.data, as: UTF8.self))
    }

    func testDenyDeclinesThePairing() async throws {
        let ask = try await h.askToPair(name: "New phone")
        let bubbleID = Announcer.remotePairingID(ask.id)
        let mine = try await bubble(bubbleID, local)
        let reply = try await call("POST", "/v1/bubbles/\(bubbleID)/actions/\(try XCTUnwrap(actionID(mine, "Deny")))", local)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(h.service.devices.count, 4)
    }

    // S3

    func testAToolApprovalBubbleRunsOnceForADesktopApp() async throws {
        var decisions: [Bool] = []
        h.bubbles.show(Announcer.approvalBubble(id: UUID(), heading: "Ghost wants to: Run npm test", detail: "npm test",
                                                decide: { decisions.append($0) }, openChat: {}, open: nil))
        for (name, token, remote) in watches() {
            let list = try await bubbles(token, remote: remote)
            let bubble = try XCTUnwrap(list.first { ($0["id"] as? String)?.hasPrefix("approval:") == true }, name)
            XCTAssertEqual((bubble["actions"] as? [Any])?.count, 0, name)
        }
        for (name, token, remote) in desktops() {
            let list = try await bubbles(token, remote: remote)
            XCTAssertNotNil(actionID(try XCTUnwrap(list.first { ($0["id"] as? String)?.hasPrefix("approval:") == true }, name), "Allow"), name)
        }
        let list = try await bubbles(far, remote: true)
        let bubble = try XCTUnwrap(list.first { ($0["id"] as? String)?.hasPrefix("approval:") == true })
        let id = try XCTUnwrap(bubble["id"] as? String), allow = try XCTUnwrap(actionID(bubble, "Allow"))
        let first = try await call("POST", "/v1/bubbles/\(id)/actions/\(allow)", far, remote: true)
        let second = try await call("POST", "/v1/bubbles/\(id)/actions/\(allow)", local)
        XCTAssertEqual([first.status, second.status], [200, 404])
        XCTAssertEqual(decisions, [true], "the call runs once")
    }

    func testDenyDeclinesAToolApproval() async throws {
        var decisions: [Bool] = []
        h.bubbles.show(Announcer.approvalBubble(id: UUID(), heading: "Ghost wants to: Run npm test", detail: "npm test",
                                                decide: { decisions.append($0) }, openChat: {}, open: nil))
        let list = try await bubbles(local)
        let bubble = try XCTUnwrap(list.first { ($0["id"] as? String)?.hasPrefix("approval:") == true })
        let reply = try await call("POST", "/v1/bubbles/\(try XCTUnwrap(bubble["id"] as? String))/actions/\(try XCTUnwrap(actionID(bubble, "Deny")))", local)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(decisions, [false])
    }

    // S2

    private func waitingAutomation(_ name: String) throws {
        _ = try h.api.automations.create(CreateAutomationRequest(
            definition: #"{"name": "\#(name)", "trigger": {"type": "interval", "minutes": 30, "clock": "wall"}, "action": {"type": "shell", "command": "df -h"}}"#,
            by: "remote:phone-1"))
        XCTAssertEqual(try h.api.automations.status(name.lowercased()).approval, .pending)
    }

    func testTheDesktopAppOnThisComputerApprovesAndRejectsAndKeepsTheAuthor() async throws {
        try waitingAutomation("Disk")
        try waitingAutomation("Backup")
        let approved = try await call("POST", "/v1/automations/disk/approve", local)
        XCTAssertEqual(approved.status, 200, String(decoding: approved.data, as: UTF8.self))
        XCTAssertNil(try h.api.automations.status("disk").approval)
        XCTAssertEqual(try h.api.automations.get("disk").createdBy, "remote:phone-1", "approving does not rewrite who made it")
        let rejected = try await call("POST", "/v1/automations/backup/reject", local)
        XCTAssertEqual(rejected.status, 200)
        XCTAssertEqual(try h.api.automations.status("backup").approval, .rejected)
        XCTAssertFalse(try h.api.automations.get("backup").enabled)
    }

    func testAWatchCannotApproveOrRejectAndAPairedDesktopAppCan() async throws {
        try waitingAutomation("Disk")
        for (name, token, remote) in watches() {
            for verb in ["approve", "reject"] {
                let reply = try await call("POST", "/v1/automations/disk/\(verb)", token, remote: remote)
                XCTAssertEqual(reply.status, 403, "\(name) \(verb)")
            }
        }
        XCTAssertEqual(try h.api.automations.status("disk").approval, .pending)
        let approved = try await call("POST", "/v1/automations/disk/approve", far, remote: true)
        XCTAssertEqual(approved.status, 200, String(decoding: approved.data, as: UTF8.self))
        XCTAssertNil(try h.api.automations.status("disk").approval)
        try waitingAutomation("Backup")
        let rejected = try await call("POST", "/v1/automations/backup/reject", far, remote: true)
        XCTAssertEqual(rejected.status, 200)
        XCTAssertEqual(try h.api.automations.status("backup").approval, .rejected)
    }

    func testApprovingAnUnknownAutomationIs404() async throws {
        let reply = try await call("POST", "/v1/automations/nothing/approve", local)
        XCTAssertEqual(reply.status, 404)
    }

    // S4

    func testTheBuilderListsTheFourRowsAndAnUnsupportedProbeListsNone() throws {
        let rows = try XCTUnwrap(ServerPermissions.list(probe: FakeProbe())["permissions"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["full_disk_access", "desktop", "documents", "downloads"])
        XCTAssertEqual(rows.map { $0["state"] as? String }, ["granted", "granted", "denied", "not_asked"])
        XCTAssertEqual(rows.first?["name"] as? String, "Full Disk Access")
        XCTAssertEqual((ServerPermissions.list(probe: UnsupportedServerPermissionProbe())["permissions"] as? [Any])?.count, 0)
    }

    func testAPairedPhoneOrDesktopAppReadsThePermissionsAndAWatchDoesNot() async throws {
        h.controller.server!.permissionProbe = FakeProbe()
        for (_, token, remote) in desktops() {
            let mine = try await call("GET", "/v1/settings/permissions", token, remote: remote)
            XCTAssertEqual(mine.status, 200)
            XCTAssertEqual((mine.json["permissions"] as? [[String: Any]])?.count, 4)
        }
        for (name, token, remote) in watches() {
            let code = try await status("GET", "/v1/settings/permissions", token, remote: remote)
            XCTAssertEqual(code, 403, name)
        }
    }

    func testWithoutAProbeTheListIsEmpty() async throws {
        let mine = try await call("GET", "/v1/settings/permissions", local)
        XCTAssertEqual(mine.status, 200)
        XCTAssertEqual((mine.json["permissions"] as? [Any])?.count, 0)
    }

    func testARevokedDeviceIsRefusedOnTheNextCall() async throws {
        let id = try XCTUnwrap(h.service.devices.first { $0.name == "Local PC" }?.id)
        XCTAssertTrue(h.service.revoke(id))
        let reply = try await call("GET", "/v1/settings/permissions", local)
        XCTAssertEqual(reply.status, 401)
    }
}
