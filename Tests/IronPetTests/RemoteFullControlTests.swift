import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer
@testable import IronPetMacServer

/// Every paired phone and desktop app has full control: it calls what the desktop app on the server's own computer calls, with no per-device
/// grant. A watch and a Mac sync peer keep the old refusals. The far devices pair and call with a forwarded origin, so they are neither a local
/// pairing nor a local request.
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
    private var watch = ""
    private var watchID = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private var promptsBefore: URL?
    private var promptDirectory: URL?

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config, usage: UsageStore(database: APITestSupport.memoryDatabase()))
        h.controller.server!.serveFront = true
        h.api.attach(capture: CaptureService(store: CaptureFixtures.store(), config: { Config().screenCapture }))
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        let pc = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"])
        local = pc.token
        localID = pc.deviceID
        let far = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        remote = far.token
        remoteID = far.deviceID
        // The phone pairs from another computer too: a phone has no same-machine rule, and it must not need one.
        let ph = try await h.pairDevice(name: "Phone", headers: network)
        phone = ph.token
        phoneID = ph.deviceID
        // A watch pairs through its phone, so its row is written straight to the store with a token of its own.
        let watchDevice = RemoteDevice(id: "watch-1", name: "Watch", created: Date(), kind: .watch)
        try h.service.store.add(watchDevice, tokenHash: RemoteHash.hex("watch-token"))
        watch = "watch-token"
        watchID = watchDevice.id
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

    private func code(_ reply: RemoteReply) -> String? { (reply.json["error"] as? [String: Any])?["code"] as? String }

    private func message(_ reply: RemoteReply) -> String { (reply.json["error"] as? [String: Any])?["message"] as? String ?? "" }

    private func pairMac() async throws -> RemoteServerHarness.Paired {
        try await h.pairDevice(name: "Mac peer", extra: ["device_kind": "mac", "node_id": NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")])
    }

    private func waitingAutomation(_ name: String) throws -> String {
        try h.api.automations.create(CreateAutomationRequest(
            definition: #"{"name": "\#(name)", "trigger": {"type": "interval", "minutes": 30, "clock": "wall"}, "action": {"type": "shell", "command": "df -h"}}"#,
            by: "remote:phone-1")).id
    }

    // MARK: S1 a far phone and a far desktop app call what the desktop app on this computer calls

    func testAFarPhoneAndAFarDesktopAppCallTheRoutesThatWereOpenWithFullControl() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-fullcontrol-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (who, token) in [("phone", phone), ("far desktop", remote)] {
            let prompt = try await call("PUT", "/v1/prompts/memory-instructions", as: token, ["text": "From \(who)."], network: true)
            XCTAssertEqual(prompt.status, 200, who)
            let id = try waitingAutomation("Disk \(who.prefix(2))")
            let approve = try await call("POST", "/v1/automations/\(id)/approve", as: token, [:], network: true)
            XCTAssertEqual(approve.status, 200, "\(who): \(String(decoding: approve.data, as: UTF8.self))")
            let short = try await call("POST", "/v1/devices/short-code", as: token, ["code": "123456"], network: true)
            XCTAssertEqual(short.status, 200, who)
            let other = try await h.pairDevice(name: "Other for \(who)", extra: ["device_kind": "windows"], headers: network)
            let removed = try await call("DELETE", "/v1/devices/\(other.deviceID)", as: token, network: true)
            XCTAssertEqual(removed.status, 200, who)
            let file = dir.appendingPathComponent("\(who.prefix(2)).txt")
            let write = try await call("POST", "/v1/tools/call", as: token, ["name": RemoteMacControl.writeName, "arguments": ["path": file.path, "content": "x"], "agent": "claude"], network: true)
            XCTAssertEqual(write.status, 200, who)
            XCTAssertEqual((write.json["result"] as? [String: Any])?["isError"] as? Bool, false, "\(who): \(String(decoding: write.data, as: UTF8.self))")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), who)
            let shell = try await call("POST", "/v1/tools/call", as: token, ["name": "shell_run", "arguments": ["command": "echo hi", "cwd": dir.path], "agent": "claude"], network: true)
            XCTAssertEqual((shell.json["result"] as? [String: Any])?["isError"] as? Bool, false, "\(who): \(String(decoding: shell.data, as: UTF8.self))")
        }
    }

    func testAFarPhoneSavesSettingsRulesAndAutomationLogsAndReadsTheDesktopSections() async throws {
        let patch = try await call("PATCH", "/v1/settings", as: phone, ["journal": ["retentionDays": 30]], network: true)
        XCTAssertEqual(patch.status, 200)
        XCTAssertEqual(config.config.journal.retentionDays, 30)
        let rule = try await call("POST", "/v1/writing-style", as: phone, ["text": "Be brief.", "scope": "site:example.com"], network: true)
        XCTAssertEqual(rule.status, 200)
        let logs = try await call("DELETE", "/v1/automations/logs", as: phone, network: true)
        XCTAssertEqual(logs.status, 200)
        let read = try await call("GET", "/v1/settings", as: phone, network: true)
        XCTAssertNotNil(read.json["memory"], "the desktop sections")
    }

    func testAFarDesktopAppSavesSettingsPromptsRulesAndAutomationLogs() async throws {
        let patch = try await far("PATCH", "/v1/settings", ["journal": ["retentionDays": 30]])
        XCTAssertEqual(patch.status, 200)
        XCTAssertEqual(config.config.journal.retentionDays, 30)
        let rule = try await far("POST", "/v1/writing-style", ["text": "Be brief.", "scope": "site:example.com"])
        XCTAssertEqual(rule.status, 200)
        let logs = try await far("DELETE", "/v1/automations/logs")
        XCTAssertEqual(logs.status, 200)
        let read = try await far("GET", "/v1/settings")
        XCTAssertNotNil(read.json["memory"])
    }

    func testAPairingStoresNoScopeAndTheAccessRestsOnTheKind() async throws {
        for id in [remoteID, localID, phoneID] { XCTAssertEqual(try XCTUnwrap(h.service.devices.first { $0.id == id }).scopes, [], id) }
        // A row written by an older build keeps a stored `desktop` scope. Nothing reads it.
        XCTAssertTrue(h.service.store.setScope("desktop", granted: true, device: watchID))
        let reply = try await call("PUT", "/v1/prompts/memory-instructions", as: watch, ["text": "x"])
        XCTAssertEqual(code(reply), "desktop_only")
    }

    // MARK: S3 a watch and a Mac peer are refused, in words that do not mention Full control

    func testAWatchAndAMacPeerGetDesktopOnlyWithAMessageThatNamesNoSwitch() async throws {
        let mac = try await pairMac()
        for (who, token) in [("watch", watch), ("Mac peer", mac.token)] {
            for (method, path, body) in [("PUT", "/v1/prompts/memory-instructions", ["text": "x"] as [String: Any]?), ("DELETE", "/v1/automations/logs", nil),
                                         ("POST", "/v1/devices/short-code", ["code": "123456"])] {
                let reply = try await call(method, path, as: token, body)
                XCTAssertEqual(reply.status, 403, "\(who) \(method) \(path)")
                XCTAssertEqual(code(reply), "desktop_only", "\(who) \(method) \(path)")
                let text = message(reply)
                XCTAssertFalse(text.contains("Full control"), text)
                XCTAssertTrue(text.contains(h.service.hostName()), text)
            }
        }
        let patch = try await call("PATCH", "/v1/settings", as: watch, ["journal": ["retentionDays": 30]])
        XCTAssertEqual(patch.status, 403)
        XCTAssertNotEqual(config.config.journal.retentionDays, 30)
    }

    func testAnUnauthenticatedRequestAndARevokedTokenAre401() async throws {
        let none = try await h.request("PUT", "/v1/prompts/memory-instructions", body: ["text": "x"])
        XCTAssertEqual(none.status, 401)
        XCTAssertTrue(h.service.revoke(remoteID))
        let gone = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "x"])
        XCTAssertEqual(gone.status, 401)
        // A device that returns pairs again with its code and is in at once.
        let again = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        XCTAssertNotEqual(again.deviceID, remoteID)
        let reply = try await call("PUT", "/v1/prompts/memory-instructions", as: again.token, ["text": "x"], network: true)
        XCTAssertEqual(reply.status, 200)
    }

    // MARK: Screen text and the privacy calls

    func testAPhoneAndAFarDesktopAppReadScreenTextAndReachThePrivacyCallsWithoutTheScreenScope() async throws {
        for (who, token) in [("phone", phone), ("far desktop", remote)] {
            let journal = try await call("GET", "/v1/journal/days", as: token, network: true)
            XCTAssertEqual(journal.status, 200, who)
            let pause = try await call("POST", "/v1/screen/pause", as: token, ["minutes": 5], network: true)
            XCTAssertEqual(pause.status, 200, "\(who): \(String(decoding: pause.data, as: UTF8.self))")
            let patch = try await call("PATCH", "/v1/settings", as: token, ["screenCapture": ["enabled": false]], network: true)
            XCTAssertEqual(patch.status, 200, who)
        }
        let watchJournal = try await call("GET", "/v1/journal/days", as: watch)
        XCTAssertEqual(watchJournal.status, 403, "a watch still needs the Screen text scope")
        XCTAssertTrue(h.service.setScreenAccess(watchID, granted: true), "the watch keeps its switch")
    }

    // MARK: The routes that stay on the server's computer

    func testAFarPhoneAndAFarDesktopAppCannotUseTheRoutesThatStayOnTheServersComputer() async throws {
        let calls: [(String, String, [String: Any]?)] = [
            ("POST", "/v1/devices/pairing", nil),
            ("POST", "/v1/devices/revoke-others", ["confirm": true]),
            ("POST", "/v1/devices/pair-mac", ["link": "ironpet://pair"]),
        ]
        for token in [remote, phone] {
            for (method, path, body) in calls {
                let reply = try await call(method, path, as: token, body, network: true)
                XCTAssertEqual(reply.status, 403, "\(method) \(path)")
                XCTAssertEqual(code(reply), "server_computer_only", "\(method) \(path)")
                XCTAssertTrue(message(reply).contains("only be done on the computer that runs ironpet"), message(reply))
            }
        }
        XCTAssertEqual(h.service.devices.count, 4, "revoke-others signed nobody out")
        let local = try await call("POST", "/v1/devices/pairing", as: local)
        XCTAssertEqual(local.status, 200)
    }

    // MARK: S5 the full-control route stays for old desktop apps and changes nothing

    func testTheFullControlRouteAnswersTrueForAPhoneOrADesktopAppAndKeepsItsChecks() async throws {
        let mac = try await pairMac()
        for id in [phoneID, remoteID] {
            let reply = try await call("PUT", "/v1/devices/\(id)/full-control", as: local, ["granted": false])
            XCTAssertEqual(reply.status, 200)
            XCTAssertEqual(reply.json["id"] as? String, id)
            XCTAssertEqual(reply.json["full_control"] as? Bool, true)
        }
        XCTAssertEqual(try XCTUnwrap(h.service.devices.first { $0.id == remoteID }).scopes, [], "nothing was written")
        let again = try await far("PUT", "/v1/prompts/memory-instructions", ["text": "still in"])
        XCTAssertEqual(again.status, 200, "the device keeps its access on its next call")
        let own = try await far("PUT", "/v1/devices/\(remoteID)/full-control", ["granted": false])
        XCTAssertEqual(own.status, 400)
        XCTAssertEqual(code(own), "invalid")
        let missing = try await call("PUT", "/v1/devices/nobody/full-control", as: local, ["granted": true])
        XCTAssertEqual(missing.status, 404)
        for id in [watchID, mac.deviceID] {
            let reply = try await call("PUT", "/v1/devices/\(id)/full-control", as: local, ["granted": true])
            XCTAssertEqual(reply.status, 400, id)
        }
        let bad = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: local, ["granted": "yes"])
        XCTAssertEqual(bad.status, 400)
        let watchCaller = try await call("PUT", "/v1/devices/\(remoteID)/full-control", as: watch, ["granted": true])
        XCTAssertEqual(code(watchCaller), "desktop_only")
    }

    func testTheDevicesListAndMeCarryFullControlTrueForAPhoneAndADesktopAppAndFalseForAWatchAndAMac() async throws {
        let mac = try await pairMac()
        let list = try await call("GET", "/v1/devices", as: local)
        let rows = try XCTUnwrap(list.json["devices"] as? [[String: Any]])
        for (id, expected) in [(remoteID, true), (localID, true), (phoneID, true), (watchID, false), (mac.deviceID, false)] {
            XCTAssertEqual(rows.first { $0["id"] as? String == id }?["full_control"] as? Bool, expected, id)
        }
        for (token, expected, sameMachine) in [(local, true, true), (remote, true, false), (phone, true, false), (watch, false, false), (mac.token, false, false)] {
            let me = try await call("GET", "/v1/devices/me", as: token, network: !sameMachine)
            XCTAssertEqual(me.json["full_control"] as? Bool, expected, token)
            XCTAssertEqual(me.json["same_machine"] as? Bool, sameMachine, token)
        }
    }

    func testRevokingAFarDesktopAppEndsItsToken() async throws {
        let removed = try await call("DELETE", "/v1/devices/\(remoteID)", as: phone, network: true)
        XCTAssertEqual(removed.status, 200, "a phone may revoke another device")
        let gone = try await far("GET", "/v1/devices/me")
        XCTAssertEqual(gone.status, 401)
        let own = try await call("DELETE", "/v1/devices/\(phoneID)", as: phone, network: true)
        XCTAssertEqual(own.status, 400, "not its own device")
    }

    func testOnlyAPhoneOrADesktopAppHasTheRule() {
        func device(_ kind: SyncPeerKind, scopes: Set<String> = []) -> IronPetCore.RemoteDevice { IronPetCore.RemoteDevice(id: kind.rawValue, name: "d", created: Date(), scopes: scopes, kind: kind) }
        for kind in [SyncPeerKind.phone, .windows] { XCTAssertTrue(RemoteDesktopHost.isLocalDesktop(device(kind), local: false), kind.rawValue) }
        for kind in [SyncPeerKind.watch, .mac] {
            XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(device(kind, scopes: ["desktop", RemoteScope.screen, RemoteScope.control]), local: true), kind.rawValue)
        }
    }
}
