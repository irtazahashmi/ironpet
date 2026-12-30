import XCTest
@testable import IronPetCore

/// The voice agent with a desktop app on another computer: the gate (S4, S5, S6), the owner device and the 409 (S3), the screen of the run (S1)
/// and a connection that drops mid-request (S7).
@MainActor
final class VoiceAgentOwnerTests: XCTestCase {
    private func device(_ id: String, kind: SyncPeerKind = .windows, scopes: Set<String> = [RemoteScope.desktop], local: Bool = false) -> RemoteDevice {
        RemoteDevice(id: id, name: "Device \(id)", created: Date(), scopes: scopes, kind: kind, localPairing: local)
    }

    // MARK: The gate

    func testTheGateRestsOnTheServersRecordsAndNotOnTheClient() async {
        let same = device("a", scopes: [], local: true)
        let remote = device("b")
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(same, local: true, channelOpen: false), .sameMachine)
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(remote, local: false, channelOpen: true), .remote)
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(remote, local: false, channelOpen: false), .refused, "no open tool channel")
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(device("c", scopes: []), local: false, channelOpen: true), .refused, "no Full control")
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(device("d", kind: .phone), local: false, channelOpen: true), .refused, "a phone never passes")
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(device("e", kind: .mac), local: false, channelOpen: true), .refused)
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(device("f", kind: .phone, local: true), local: true, channelOpen: true), .refused)
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(nil, local: true, channelOpen: true), .refused)
        XCTAssertTrue(RemoteDesktopHost.mayUseVoiceAgent(remote, local: false, channelOpen: true))
        XCTAssertFalse(RemoteDesktopHost.mayUseVoiceAgent(remote, local: false, channelOpen: false))
    }

    /// A Windows server has no adapters of its own: the desktop app on its own computer acts through its tool channel, and without one
    /// it reads the sentence that tells it to turn Desktop control on. A phone still fails.
    func testAServerWithNoAdaptersSendsTheSameMachineAppThroughItsToolChannel() async {
        let same = device("a", scopes: [], local: true)
        func access(_ d: RemoteDevice?, local: Bool = true, open: Bool) -> RemoteDesktopHost.VoiceAgentAccess {
            RemoteDesktopHost.voiceAgentAccess(d, local: local, channelOpen: open, hostActsThroughDevice: true)
        }
        XCTAssertEqual(access(same, open: true), .remote)
        XCTAssertEqual(access(same, open: false), .sameMachineNoChannel)
        XCTAssertFalse(RemoteDesktopHost.mayUseVoiceAgent(same, local: true, channelOpen: false, hostActsThroughDevice: true))
        XCTAssertTrue(RemoteDesktopHost.mayUseVoiceAgent(same, local: true, channelOpen: true, hostActsThroughDevice: true))
        XCTAssertEqual(RemoteDesktopHost.channelClosedText, "Turn on Desktop control in the desktop app first.")
        XCTAssertEqual(access(device("f", kind: .phone, local: true), open: true), .refused, "a phone never passes")
        XCTAssertEqual(access(device("p", kind: .phone), local: false, open: true), .refused)
        XCTAssertEqual(access(device("b"), local: false, open: true), .remote, "another computer still passes with its channel")
        XCTAssertEqual(access(device("b"), local: false, open: false), .refused)
        XCTAssertEqual(access(same, local: false, open: true), .refused, "a request that did not come in on the loopback listener")
        XCTAssertEqual(RemoteDesktopHost.voiceAgentAccess(same, local: true, channelOpen: false), .sameMachine, "a Mac server keeps its adapters")
    }

    /// A server with no voice agent engine answers 503 with the sentence for Mac or Windows.
    func testTheTextOfAServerWithNoEngineNamesMacAndWindows() async {
        XCTAssertEqual(DesktopAgentAPI.hostUnavailableText, "the voice agent runs on a Mac or Windows server")
    }

    /// The base screen of a Windows server refuses every call, and the refusal is counted.
    func testTheBaseScreenOfAServerWithNoAdaptersRefusesEveryCall() async {
        let calls = RefusingDeviceCalls()
        do {
            _ = try await calls.call("desktop_screenshot", [:])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? DeviceDesktopFailure, .failed(DesktopHostAgent.refusalText))
        }
        XCTAssertEqual(calls.refused, 1)
    }

    // MARK: The owner

    private var local: FakeScreen!
    private var agent: DesktopAgent!
    private var runner: DesktopAgentRunner!
    private var api: DesktopAgentAPI!
    private var provider: FakeProvider?
    private var phone: FakeDeviceCalls!
    private var remoteScreens = 0
    private var holdFailureCard = false

    override func setUp() async throws {
        try await super.setUp()
        local = FakeScreen()
        agent = DesktopAgent(screen: local, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
        var config = Config()
        config.desktopControl.enabled = true
        let store = ConfigStore(memory: config)
        runner = DesktopAgentRunner(agent: agent, config: { store.config })
        runner.sleeper = { [unowned self] seconds in
            // A failure card stays up only for the test that reads it.
            if seconds >= DesktopAgentRunner.answerTimeout || (holdFailureCard && seconds == DesktopCard.failureSeconds) {
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
        }
        runner.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        api = DesktopAgentAPI(runner: runner, events: APIEventBus(), settings: SettingsAPI(store: store))
        api.makeRemoteScreen = { [unowned self] calls in
            remoteScreens += 1
            let screen = DeviceDesktopScreen(device: calls)
            screen.onLost = { [weak runner] text in runner?.connectionLost(text) }
            return screen
        }
        phone = FakeDeviceCalls()
        phone.replies["desktop_read"] = DeviceDesktopReply(text: DeviceDesktopScreenTests.read)
    }

    private func caller(_ id: String, remote: Bool) -> DesktopAgentCaller {
        DesktopAgentCaller(deviceID: id, name: "Device \(id)", remote: remote ? phone : nil)
    }

    /// The id the screen of the remote run gives the Archive button. A button called Send would ask first, in any app.
    private func archiveID() async throws -> Int {
        let tree = await DeviceDesktopScreen(device: phone).readTree()
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains("Archive") }, tree.text)
        let open = try XCTUnwrap(line.firstIndex(of: "["))
        let close = try XCTUnwrap(line.firstIndex(of: "]"))
        return try XCTUnwrap(Int(line[line.index(after: open)..<close]))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    func testEveryActionOfARemoteRunGoesToTheDevicesChannelAndNoneToTheServersOwnScreen() async throws {
        let archive = try await archiveID()
        provider = FakeProvider([[DesktopToolCall(name: "press", args: ["id": archive])], [DesktopToolCall(name: "done", args: ["summary": "Pressed.", "check": "sent"])]])
        try api.start(transcript: "archive it", caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        XCTAssertEqual(remoteScreens, 1)
        XCTAssertTrue(phone.names.contains("desktop_press"), "\(phone.names)")
        XCTAssertTrue(local.performed.isEmpty, "the server's own adapters did nothing")
        XCTAssertEqual(local.reads, 0, "the server's own screen was not read")
    }

    /// S2 for an engine that acts only through a device (the Windows server): a step that sends asks first, and no press reaches the
    /// device before `approve` or after `deny`.
    func testASendStepOfARunThroughTheDeviceWaitsForApprovalAndDenyNeverPresses() async throws {
        phone.replies["desktop_read"] = DeviceDesktopReply(text: DeviceDesktopScreenTests.read.replacingOccurrences(of: "\"Archive\"", with: "\"Send\""))
        let send = try await {
            let tree = await DeviceDesktopScreen(device: phone).readTree()
            let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains("Send") }, tree.text)
            let open = try XCTUnwrap(line.firstIndex(of: "["))
            let close = try XCTUnwrap(line.firstIndex(of: "]"))
            return try XCTUnwrap(Int(line[line.index(after: open)..<close]))
        }()
        // Approved: the press goes out only after the answer.
        provider = FakeProvider([[DesktopToolCall(name: "press", args: ["id": send])], [DesktopToolCall(name: "done", args: ["summary": "Sent.", "check": "sent"])]])
        try api.start(transcript: "send it", caller: caller("b", remote: true))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        XCTAssertFalse(phone.names.contains("desktop_press"), "nothing pressed before the answer: \(phone.names)")
        try api.approve(caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        XCTAssertTrue(phone.names.contains("desktop_press"), "\(phone.names)")

        // Denied: no press at all.
        let pressed = phone.names.filter { $0 == "desktop_press" }.count
        provider = FakeProvider([[DesktopToolCall(name: "press", args: ["id": send])], [DesktopToolCall(name: "done", args: ["summary": "Left it.", "check": "x"])]])
        try api.start(transcript: "send it again", caller: caller("b", remote: true))
        try await waitUntil("the question shows again") { self.runner.view.mode == .asking }
        try api.deny(caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        XCTAssertEqual(phone.names.filter { $0 == "desktop_press" }.count, pressed, "a denied step presses nothing")
        XCTAssertTrue(local.performed.isEmpty)
    }

    func testARemoteRunIsNotOfferedTheToolsTheDeviceCannotDo() async throws {
        provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "x", "check": "y"])]])
        try api.start(transcript: "hello", caller: caller("b", remote: true))
        XCTAssertEqual(agent.hiddenTools, DeviceDesktopScreen.unsupportedTools)
        try await XCTUnwrap(api.currentRun).value
        try await waitUntil("released") { self.api.owner == nil }
        // The next request of the server's own computer has the tools and its own screen back.
        try api.start(transcript: "again", caller: caller("a", remote: false))
        XCTAssertTrue(agent.hiddenTools.isEmpty)
        XCTAssertTrue(agent.screen === local)
    }

    func testAnotherDeviceGetsA409WhileTheFirstOwnsTheRunAndSeesNothingOfIt() async throws {
        let first = caller("b", remote: true)
        try api.listening(caller: first)
        XCTAssertEqual(api.owner, "b")
        XCTAssertThrowsError(try api.listening(caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertThrowsError(try api.start(transcript: "hello", caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertThrowsError(try api.setMode(on: true, reason: nil, caller: caller("c", remote: false))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertThrowsError(try api.stop(caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertThrowsError(try api.approve(caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }

        let mine = api.json(viewer: "b")
        XCTAssertEqual(mine["owner"] as? String, "you")
        XCTAssertEqual(mine["mode"] as? String, "listening")
        let theirs = api.json(viewer: "c")
        XCTAssertEqual(theirs["owner"] as? String, "other")
        XCTAssertEqual(theirs["mode"] as? String, "idle", "a view owned by another device shows nothing")
        XCTAssertEqual(theirs["title"] as? String, "")
        XCTAssertNil(theirs["card"])
        XCTAssertNil(theirs["target"])
    }

    func testTheRunIsFreeForAnotherDeviceOnceItEnds() async throws {
        provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "Done.", "check": "ok"])]])
        try api.start(transcript: "hello", caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        try await waitUntil("the view is idle and the owner gone") { self.api.owner == nil }
        XCTAssertNoThrow(try api.listening(caller: caller("c", remote: true)))
        XCTAssertEqual(api.owner, "c")
    }

    func testAnAnswerToTheCardOfAnotherDevicesRunIsRefused() async throws {
        let archive = try await archiveID()
        provider = FakeProvider([[DesktopToolCall(name: "press", args: ["id": archive, "needs_confirmation": true])],
                                 [DesktopToolCall(name: "done", args: ["summary": "Stopped.", "check": "no"])]])
        try api.start(transcript: "archive it", caller: caller("b", remote: true))
        try await waitUntil("the card asks") { self.runner.view.mode == .asking }
        XCTAssertEqual(runner.view.card?.kind, "approval", "the card asks, and it is drawn by the owner's app")
        XCTAssertThrowsError(try api.approve(caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertTrue(phone.names.allSatisfy { $0 != "desktop_press" }, "nothing ran without the owner's yes")
        try api.deny(caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
    }

    func testTheConnectionDroppingStopsTheRequestSaysSoAndRetriesNothing() async throws {
        let archive = try await archiveID()
        holdFailureCard = true
        provider = FakeProvider([[DesktopToolCall(name: "press", args: ["id": archive])], [DesktopToolCall(name: "press", args: ["id": archive])],
                                 [DesktopToolCall(name: "done", args: ["summary": "x", "check": "y"])]])
        phone.failure = nil
        let lost = DeviceDesktopFailure.resultUnknown(device: "Studio laptop")
        phone.replies["desktop_press"] = DeviceDesktopReply(text: "ok")
        // The channel closes once the second press went out: its answer never comes.
        phone.failWhen = { name, before in name == "desktop_press" && before == 1 ? lost : nil }
        try api.start(transcript: "archive it", caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        try await waitUntil("the card says so \(runner.view.mode) \(runner.view.title) \(String(describing: runner.view.card?.text)) \(phone.names)") { self.runner.view.card?.text.contains("dropped") == true || self.runner.view.title.contains("dropped") }
        let presses = phone.names.filter { $0 == "desktop_press" }.count
        XCTAssertEqual(presses, 2, "the lost press was not sent again, and the third turn never ran: \(phone.names)")
    }

    func testTheServersOwnComputerKeepsItsOwnScreenAndAllTools() async throws {
        provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "x", "check": "y"])]])
        try api.start(transcript: "hello", caller: caller("a", remote: false))
        XCTAssertTrue(agent.screen === local)
        XCTAssertEqual(remoteScreens, 0)
        XCTAssertTrue(agent.hiddenTools.isEmpty)
        try await XCTUnwrap(api.currentRun).value
    }

    func testTheServersOwnComputerGetsItsScreenBackAfterARemoteRunAndWaitsWhileOneRuns() async throws {
        provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "x", "check": "y"])]])
        try api.listening(caller: caller("b", remote: true))
        XCTAssertThrowsError(try api.listening(caller: nil)) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        try api.start(transcript: "hello", caller: caller("b", remote: true))
        try await XCTUnwrap(api.currentRun).value
        try await waitUntil("released") { self.api.owner == nil }
        XCTAssertTrue(agent.screen === local, "a call with no caller must not reach the old device's screen")
        XCTAssertTrue(agent.hiddenTools.isEmpty)
    }
}
