import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// A valid code is enough for a phone or a desktop app, over the real listener: no Allow, and full access for a phone and a desktop
/// app alike. Each device that paired over the network leaves a notice with Remove.
@MainActor
final class RemoteCodePairingServerTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var local = "", localID = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]

    override func setUp() async throws {
        TestMemory.isolate()
        h = RemoteServerHarness(automations: [])
        h.controller.server!.serveFront = true
        try await h.start()
        let pc = try await h.pairDevice(name: "Local PC", extra: ["device_kind": "windows"])
        local = pc.token
        localID = pc.deviceID
    }

    override func tearDown() async throws { await h.stop() }

    private func noticeID(_ deviceID: String) -> String { BubbleBuilders.remotePairedID(deviceID) }

    private func bubble(_ id: String, as token: String, network remote: Bool) async throws -> [String: Any]? {
        let reply = try await h.request("GET", "/v1/bubbles", token: token, headers: remote ? network : [:])
        return (reply.json["bubbles"] as? [[String: Any]])?.first { $0["id"] as? String == id }
    }

    private func titles(_ bubbles: [String: Any]?) -> (title: String?, actions: [String]) {
        (bubbles?["title"] as? String, (bubbles?["actions"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String })
    }

    // MARK: S1

    func testADesktopAppOnAnotherComputerIsInAtOnceWithFullControlAndNoAllowBubble() async throws {
        let far = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        XCTAssertFalse(h.api.bubbles.list().contains { $0.id.hasPrefix("remote-pairing:") }, "no Allow bubble")
        let desktopOnly = try await h.request("PUT", "/v1/prompts/memory-instructions", token: far.token, body: ["text": "x"], headers: network)
        XCTAssertEqual(desktopOnly.status, 200)
        let id = try h.api.automations.create(CreateAutomationRequest(
            definition: #"{"name": "Disk", "trigger": {"type": "interval", "minutes": 30, "clock": "wall"}, "action": {"type": "shell", "command": "df -h"}}"#,
            by: "remote:phone-1")).id
        XCTAssertEqual(try h.api.automations.status(id).approval, .pending)
        let approve = try await h.request("POST", "/v1/automations/\(id)/approve", token: far.token, body: [:], headers: network)
        XCTAssertEqual(approve.status, 200, String(decoding: approve.data, as: UTF8.self))
    }

    // MARK: S6

    func testAPhoneWithAValidCodeIsInAtOnceAndHoldsNoScope() async throws {
        let phone = try await h.pairDevice(name: "Ana's iPhone", headers: network)
        XCTAssertEqual(try XCTUnwrap(h.service.devices.first { $0.id == phone.deviceID }).scopes, [])
        let screen = try await h.request("GET", "/v1/screen/recent", token: phone.token, headers: network)
        XCTAssertNotEqual(screen.status, 403)
        let prompt = try await h.request("PUT", "/v1/prompts/memory-instructions", token: phone.token, body: ["text": "x"], headers: network)
        XCTAssertEqual(prompt.status, 200, "full access rests on the kind, not on a scope")
        let claimed = try await h.pairDevice(name: "Phone as PC", extra: ["device_kind": "windows"], headers: network)
        let claimedSave = try await h.request("PUT", "/v1/prompts/memory-instructions", token: claimed.token, body: ["text": "x"], headers: network)
        XCTAssertEqual(claimedSave.status, 200, "the kind is what the client says, so a valid code makes a desktop app of it")
    }

    // MARK: S7

    func testADeviceThatPairedOverTheNetworkGetsANoticeWithRemoveForPairedPhonesAndDesktopApps() async throws {
        let far = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        let phone = try await h.pairDevice(name: "Ana's iPhone", headers: network)
        let name = h.service.hostName()
        let forPhone = try await bubble(noticeID(phone.deviceID), as: phone.token, network: true)
        XCTAssertEqual(titles(forPhone).title, "Ana's iPhone paired with \(name)")
        XCTAssertEqual(titles(forPhone).actions, ["Remove"], "a paired phone sees the notice with the button")
        let watch = try h.addWatch()
        let watchView = try await bubble(noticeID(phone.deviceID), as: watch, network: false)
        XCTAssertEqual(titles(watchView).actions, [], "a watch sees the text without the button")
        for (who, token, remote) in [("Mac", local, false), ("same-computer desktop", local, false), ("far desktop", far.token, true)] {
            let notice = try await bubble(noticeID(phone.deviceID), as: token, network: remote)
            XCTAssertEqual(titles(notice).actions, ["Remove"], who)
        }
        let macButtons = h.api.bubbles.list().first { $0.id == noticeID(phone.deviceID) }?.actions.map(\.title)
        XCTAssertEqual(macButtons, ["Remove"], "the Mac's own bubble has the button")
        let remove = try await h.request("POST", "/v1/bubbles/\(noticeID(phone.deviceID))/actions/remove", token: far.token, body: [:], headers: network)
        XCTAssertEqual(remove.status, 200)
        XCTAssertFalse(h.service.devices.contains { $0.id == phone.deviceID })
        let after = try await h.request("GET", "/v1/devices/me", token: phone.token, headers: network)
        XCTAssertEqual(after.status, 401)
        let watchRemove = try await h.request("POST", "/v1/bubbles/\(noticeID(far.deviceID))/actions/remove", token: watch, body: [:])
        XCTAssertNotEqual(watchRemove.status, 200)
        XCTAssertTrue(h.service.devices.contains { $0.id == far.deviceID })
    }

    func testTheServersOwnDesktopAppPairingOnLoopbackGetsNoNotice() async throws {
        XCTAssertFalse(h.api.bubbles.list().contains { $0.id == noticeID(localID) })
        XCTAssertFalse(h.api.bubbles.list().contains { $0.id.hasPrefix("remote-paired:") })
    }

    func testTheNoticeIsListedAsTheMacShowsItBesideThePet() async throws {
        let phone = try await h.pairDevice(name: "Ana's iPhone", headers: network)
        let notice = try XCTUnwrap(h.api.bubbles.list().first { $0.id == noticeID(phone.deviceID) })
        XCTAssertEqual(notice.title, "Ana's iPhone paired with \(h.service.hostName())")
        XCTAssertTrue(notice.macOnly)
        XCTAssertNotNil(notice.expires)
    }
}
