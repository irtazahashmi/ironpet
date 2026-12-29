import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// Full control: a desktop app on another computer that paired with a code holds it from the start, and the user or another desktop app
/// with Full control can take it back. The device pairs and calls with a forwarded origin, so it is neither a local pairing nor a local request.
@MainActor
final class RemoteFullControlTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var local = ""
    private var localID = ""
    private var remote = ""
    private var remoteID = ""
    private var phone = ""
    private var phoneID = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private var promptsBefore: URL?
    private var promptDirectory: URL?

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config, usage: UsageStore(database: APITestSupport.memoryDatabase()))
        h.controller.server!.serveFront = true
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        let pc = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"])
        local = pc.token
        localID = pc.deviceID
        let far = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        remote = far.token
        remoteID = far.deviceID
        let ph = try await h.pairDevice(name: "Phone")
        phone = ph.token
        phoneID = ph.deviceID
        // These tests save prompts over PUT /v1/prompts. The harness sets the shared folder again while it starts, so the folder of its own is set last. Without a directory of their own the saved text stays in the shared test
        // prompt folder and a later test (SessionRolloverTests) builds its memory preamble from it.
        promptsBefore = PromptStore.directory
        promptDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-fullcontrol-prompts-\(UUID().uuidString)")
        PromptStore.directory = promptDirectory!
    }

    override func tearDown() async throws {
        await h.stop()
        if let promptsBefore { PromptStore.directory = promptsBefore }
        if let promptDirectory { try? FileManager.default.removeItem(at: promptDirectory) }
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil, network: Bool = false) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body, headers: network ? self.network : [:])
    }

    private func far(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await call(method, path, as: remote, body, network: true)
    }

    /// The far desktop app holds Full control from its pairing. A test about a device without it takes it back first.
    private func takeFullControlBack() { XCTAssertTrue(h.service.setFullControlAccess(remoteID, granted: false)) }

    private func code(_ reply: RemoteReply) -> String? { (reply.json["error"] as? [String: Any])?["code"] as? String }

    // MARK: S3

    func testAGrantedDesktopOnTheNetworkSavesSettingsPromptsRulesAndAutomationLogs() async throws {
        XCTAssertTrue(h.service.setFullControlAccess(remoteID, granted: true))
        let patch = try await far("PATCH", "/v1/settings", ["journal": ["retentionDays": 30]])
        XCTAssertEqual(patch.status, 200)
        XCTAssertEqual(config.config.journal.retentionDays, 30)
        let prompt = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "Remember little."])
        XCTAssertEqual(prompt.status, 200)
        let rule = try await far("POST", "/v1/writing-style", ["text": "Be brief.", "scope": "site:example.com"])
        XCTAssertEqual(rule.status, 200)
        let logs = try await far("DELETE", "/v1/automations/logs")
        XCTAssertEqual(logs.status, 200)
        let read = try await far("GET", "/v1/settings")
        XCTAssertNotNil(read.json["memory"])
    }

    // MARK: S4

    func testAFarDesktopAppHoldsFullControlFromItsPairingWithACode() async throws {
        XCTAssertTrue(try XCTUnwrap(h.service.devices.first { $0.id == remoteID }).has(RemoteScope.desktop))
        let prompt = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "Remember little."])
        XCTAssertEqual(prompt.status, 200)
    }

    func testWithoutTheGrantTheMessageNamesTheDeviceAndSettingsDevices() async throws {
        takeFullControlBack()
        let reply = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "x"])
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(code(reply), "desktop_only")
        let message = try XCTUnwrap((reply.json["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(message.contains("Far PC"), message)
        XCTAssertTrue(message.contains("Settings → Devices"), message)
        XCTAssertTrue(message.contains(h.service.hostName()), message)
    }

    func testADesktopWithoutTheGrantIsToldAboutFullControlWhenItChangesAKeyOnlyTheDesktopSets() async throws {
        takeFullControlBack()
        let reply = try await far("PATCH", "/v1/settings", ["journal": ["retentionDays": 30]])
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(code(reply), "desktop_only")
        let message = try XCTUnwrap((reply.json["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(message.contains("Full control"), message)
        XCTAssertFalse(message.contains("phone"), message)
        // A phone still gets the phone's answer.
        let phoneReply = try await call("PATCH", "/v1/settings", as: phone, ["journal": ["retentionDays": 30]])
        XCTAssertEqual(phoneReply.status, 403)
        XCTAssertEqual(code(phoneReply), "forbidden")
    }

    // MARK: S5

    func testTakingTheGrantBackRefusesTheNextCallWithTheSameToken() async throws {
        h.service.setFullControlAccess(remoteID, granted: true)
        let first = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "One."])
        XCTAssertEqual(first.status, 200)
        XCTAssertTrue(h.service.setFullControlAccess(remoteID, granted: false))
        let second = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "Two."])
        XCTAssertEqual(second.status, 403)
        XCTAssertEqual(code(second), "desktop_only")
    }

    func testRevokingADeviceDropsItsGrantAndAReturningDeviceGetsANewOneWithItsCode() async throws {
        XCTAssertTrue(h.service.revoke(remoteID))
        let gone = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "x"])
        XCTAssertEqual(gone.status, 401)
        let again = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        XCTAssertNotEqual(again.deviceID, remoteID)
        let reply = try await call("PUT", "/v1/prompts/memory-instructions", as: again.token, ["text": "x"], network: true)
        XCTAssertEqual(reply.status, 200)
    }

    // MARK: S11

    func testOnlyADesktopAppCanHoldFullControl() async throws {
        let mac = try await h.pairDevice(name: "Mac", extra: ["device_kind": "mac"])
        XCTAssertFalse(h.service.setFullControlAccess(phoneID, granted: true))
        XCTAssertFalse(h.service.setFullControlAccess(mac.deviceID, granted: true))
        XCTAssertFalse(h.service.setFullControlAccess("nobody", granted: true))
        for id in [phoneID, mac.deviceID] {
            let reply = try await call("PUT", "/v1/devices/\(id)/full-control", as: local, ["granted": true])
            XCTAssertEqual(reply.status, 400)
        }
        let missing = try await call("PUT", "/v1/devices/nobody/full-control", as: local, ["granted": true])
        XCTAssertEqual(missing.status, 404)
        XCTAssertEqual(Set(h.service.store.devices().filter { $0.has(RemoteScope.desktop) }.map(\.id)), [localID, remoteID], "only the two desktop apps hold it")
    }

    func testAScopeWrittenByHandDoesNotOpenAPhoneAWatchOrAMac() async throws {
        let mac = try await h.pairDevice(name: "Mac", extra: ["device_kind": "mac"])
        for id in [phoneID, mac.deviceID] { h.service.store.setScope(RemoteScope.desktop, granted: true, device: id) }
        for device in h.service.store.devices() where device.id != remoteID && device.id != localID {
            XCTAssertTrue(device.has(RemoteScope.desktop))
            XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(device, local: false), device.name)
            XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(device, local: true), device.name)
        }
        let reply = try await call("PUT", "/v1/prompts/memory-instructions", as: phone, ["text": "x"])
        XCTAssertEqual(code(reply), "desktop_only")
        let macReply = try await call("PUT", "/v1/prompts/memory-instructions", as: mac.token, ["text": "x"])
        XCTAssertEqual(code(macReply), "desktop_only")
    }

    // MARK: S14

    func testAGrantedDeviceCannotUseTheRoutesThatStayOnTheServersComputer() async throws {
        let calls: [(String, String, [String: Any]?)] = [
            ("POST", "/v1/devices/pairing", nil),
            ("POST", "/v1/devices/revoke-others", ["confirm": true]),
            ("POST", "/v1/devices/pair-mac", ["link": "ironpet://pair"]),
        ]
        for (method, path, body) in calls {
            let reply = try await far(method, path, body)
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
            XCTAssertEqual(code(reply), "server_computer_only", "\(method) \(path)")
            let message = (reply.json["error"] as? [String: Any])?["message"] as? String ?? ""
            XCTAssertTrue(message.contains("only be done on the computer that runs ironpet"), "\(method) \(path): \(message)")
        }
        XCTAssertEqual(h.service.devices.count, 3, "revoke-others signed nobody out")
    }

    func testAGrantedDeviceDoesWhatTheDesktopOnTheServersComputerDoes() async throws {
        let third = try await h.pairDevice(name: "Third PC", extra: ["device_kind": "windows"], headers: network)
        let screen = try await far("PUT", "/v1/devices/\(phoneID)/screen", ["enabled": true])
        XCTAssertEqual(screen.status, 200)
        XCTAssertTrue(try XCTUnwrap(h.service.devices.first { $0.id == phoneID }).has(RemoteScope.screen))
        let short = try await far("POST", "/v1/devices/short-code", ["code": "123456"])
        XCTAssertEqual(short.status, 200)
        let own = try await far("PUT", "/v1/devices/\(remoteID)/full-control", ["granted": false])
        XCTAssertEqual(own.status, 400)
        XCTAssertEqual(code(own), "invalid")
        XCTAssertTrue(try XCTUnwrap(h.service.devices.first { $0.id == remoteID }).has(RemoteScope.desktop), "its own switch did not move")
        let patch = try await far("PATCH", "/v1/settings", ["automations": ["autoApprove": true]])
        XCTAssertEqual(patch.status, 200)
        XCTAssertTrue(config.config.automations.autoApprove)
        let desktopControl = try await far("PATCH", "/v1/settings", ["desktopControl": ["enabled": true]])
        XCTAssertEqual(desktopControl.status, 200)
        // Telegram is not set up on this host, which is the only reason these refuse.
        for (method, path, body) in [("PUT", "/v1/settings/telegram/token", ["token": "x"] as [String: Any]?), ("POST", "/v1/settings/telegram/users", ["id": 5])] {
            let reply = try await far(method, path, body)
            XCTAssertEqual(code(reply), "unavailable", "\(method) \(path)")
        }
        let taken = try await far("PUT", "/v1/devices/\(third.deviceID)/full-control", ["granted": false])
        XCTAssertEqual(taken.status, 200)
        XCTAssertEqual(taken.json["full_control"] as? Bool, false)
        let removed = try await far("DELETE", "/v1/devices/\(phoneID)")
        XCTAssertEqual(removed.status, 200)
        XCTAssertFalse(h.service.devices.contains { $0.id == phoneID })
    }

    func testTakingFullControlBackStopsTheNextScreenReadAndDesktopCallsAndRemovingItsDeviceEndsItsToken() async throws {
        let before = try await far("GET", "/v1/journal/days")
        XCTAssertEqual(before.status, 200, "Full control includes screen text")
        let taken = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: local, ["granted": false])
        XCTAssertEqual(taken.status, 200)
        let after = try await far("GET", "/v1/journal/days")
        XCTAssertEqual(after.status, 403)
        let prompt = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "x"])
        XCTAssertEqual(code(prompt), "desktop_only")
        let removed = try await call("DELETE", "/v1/devices/\(remoteID)", as: local)
        XCTAssertEqual(removed.status, 200)
        let gone = try await far("GET", "/v1/devices/me")
        XCTAssertEqual(gone.status, 401)
    }

    func testAFarDesktopAppWithFullControlTakesBackAnotherAppsFullControl() async throws {
        let third = try await h.pairDevice(name: "Third PC", extra: ["device_kind": "windows"], headers: network)
        let taken = try await far("PUT", "/v1/devices/\(third.deviceID)/full-control", ["granted": false])
        XCTAssertEqual(taken.status, 200)
        let prompt = try await call("PUT", "/v1/prompts/memory-instructions", as: third.token, ["text": "x"], network: true)
        XCTAssertEqual(code(prompt), "desktop_only")
    }

    func testAGrantedDeviceReadsScreenTextWithoutTheScreenScopeAndAPhoneNeedsIt() async throws {
        let journal = try await far("GET", "/v1/journal/days")
        XCTAssertEqual(journal.status, 200)
        let phoneJournal = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(phoneJournal.status, 403)
        let local = try await call("GET", "/v1/journal/days", as: local)
        XCTAssertEqual(local.status, 200)
    }

    // MARK: S15

    func testTheDesktopOnTheSameComputerKeepsEverythingAndSetsTheGrant() async throws {
        let me = try await call("GET", "/v1/devices/me", as: local)
        XCTAssertEqual(me.json["same_machine"] as? Bool, true)
        XCTAssertEqual(me.json["full_control"] as? Bool, true, "a desktop app that paired with a code holds Full control")
        let granted = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: local, ["granted": true])
        XCTAssertEqual(granted.status, 200)
        XCTAssertEqual(granted.json["full_control"] as? Bool, true)
        let farMe = try await far("GET", "/v1/devices/me")
        XCTAssertEqual(farMe.json["same_machine"] as? Bool, false)
        XCTAssertEqual(farMe.json["full_control"] as? Bool, true)
        let list = try await call("GET", "/v1/devices", as: local)
        let rows = try XCTUnwrap(list.json["devices"] as? [[String: Any]])
        XCTAssertEqual(rows.first { $0["id"] as? String == remoteID }?["full_control"] as? Bool, true)
        XCTAssertEqual(rows.first { $0["id"] as? String == phoneID }?["full_control"] as? Bool, false)
        let undone = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: local, ["granted": false])
        XCTAssertEqual(undone.json["full_control"] as? Bool, false)
        let bad = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: local, ["granted": "yes"])
        XCTAssertEqual(bad.status, 400)
        let pairing = try await call("POST", "/v1/devices/pairing", as: local)
        XCTAssertEqual(pairing.status, 200)
    }

    func testAPhoneCannotSetTheGrant() async throws {
        let reply = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: phone, ["granted": true])
        XCTAssertEqual(code(reply), "desktop_only")
    }

    func testTheGrantWritesAnActivityEvent() async throws {
        final class Kinds: @unchecked Sendable { var list: [String] = [] }
        let kinds = Kinds()
        h.service.activity = { kinds.list.append($0.kind.rawValue) }
        h.service.setFullControlAccess(remoteID, granted: true)
        h.service.setFullControlAccess(remoteID, granted: false)
        XCTAssertEqual(kinds.list, ["remote.full_control_granted", "remote.full_control_revoked"])
    }
}
