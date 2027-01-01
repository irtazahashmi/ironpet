import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The voice agent of a host with no screen of its own (a Windows or Linux server). The host starts `HostDesktopAgent`, a made-up desktop
/// app pairs as kind `windows` with Full control and opens its tool channel, and a scripted model stands in for the keys. Windows are
/// made up: nothing here reads a real screen, microphone or recording.
@MainActor
final class HostDesktopAgentTests: XCTestCase {
    private var host: HostApp?
    private var agent: HostDesktopAgent?
    private var sockets: [TestSocket] = []
    private var answering: [Task<Void, Never>] = []

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-agent-\(UUID().uuidString)").path)
        }
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        ConfigStore.shared.update { $0.desktopControl = Config.DesktopControl(enabled: true) }
    }

    override func tearDown() async throws {
        answering.forEach { $0.cancel() }
        answering = []
        sockets = []
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        await host?.stop()
        host = nil
        agent = nil
        AgentRegistry.live = nil
        ConfigStore.shared.update { $0.desktopControl = Config.DesktopControl(); $0.voice.provider = Config.Voice().provider }
    }

    // MARK: Made-up model and desktop

    /// Plays a script, one list of tool calls per turn. A string argument `"@Name"` is the id of the line of the tree that holds `Name`.
    private final class ScriptModel: DesktopModelProvider, @unchecked Sendable {
        let name = "Script model"
        private let lock = NSLock()
        private var next = 0
        private let turns: [[DesktopToolCall]]
        init(_ turns: [[DesktopToolCall]]) { self.turns = turns }

        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            let index: Int = lock.withLock { defer { next += 1 }; return next }
            var calls = index < turns.count ? turns[index] : []
            for number in calls.indices {
                calls[number].args = ScriptedDesktopProvider.resolve(calls[number].args, in: screen.text)
                calls[number].id = "script\(index)-\(number)"
                _ = await run(calls[number])
            }
            return DesktopTurn(text: calls.isEmpty ? "Nothing to do." : "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: calls.isEmpty ? nil : 0.02, total: 0.03)
        }
    }

    /// Thinks until the task is stopped, so a task is running while the test sends input.
    private final class WaitingModel: DesktopModelProvider, @unchecked Sendable {
        let name = "Waiting model"
        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            for _ in 0..<3000 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return DesktopTurn(text: "Nothing to do.", calls: [], stopReason: "end_turn", headers: 0.01, firstCall: nil, total: 0.03)
        }
    }

    /// What `desktop_read` answers: a made-up window of a made-up app.
    private static func tree(button: String) -> String {
        """
        {"app":"Notes","bundle":"com.apple.Notes","window":"Shopping","frame":{"x":100,"y":80,"width":600,"height":400},
         "displays":[{"x":0,"y":0,"width":1440,"height":900}],"truncated":false,"elements":[
          {"ref":"#win","depth":0,"role":"Window","name":"Shopping","frame":{"x":100,"y":80,"width":600,"height":400}},
          {"ref":"#button","depth":1,"role":"Button","name":"\(button)","frame":{"x":500,"y":420,"width":80,"height":30}}]}
        """
    }

    private func startHost(model: @escaping () -> DesktopModelProvider? = { nil }) async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Agent host", autoAllowPairing: true))
        let engine = HostDesktopAgent()
        engine.model = model
        app.add(HostApp.Extension(name: "desktop-agent", startup: { host in engine.start(on: host) }, shutdown: { _ in engine.stop() }))
        try await app.start()
        host = app
        agent = engine
        return app
    }

    private func pair(_ app: HostApp, kind: SyncPeerKind = .windows) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: "Studio \(UUID().uuidString.prefix(8).lowercased())", nodeID: nil, kind: kind,
                                     pollInterval: .milliseconds(50)).run()
    }

    private func open(_ app: HostApp, _ paired: PairedDevice) async throws -> TestSocket {
        let socket = try await TestSocket.connect(port: try XCTUnwrap(app.server.port), path: "/v1/phone-tools", token: paired.token)
        for _ in 0..<200 where !app.server.toolChannels.isReachable(deviceID: paired.deviceID) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(app.server.toolChannels.isReachable(deviceID: paired.deviceID))
        sockets.append(socket)
        return socket
    }

    /// Answers the host's calls like the desktop app: `desktop_read` with the made-up window, `desktop_press` according to `press`, and
    /// anything else with "ok". `press` returns false to leave a press unanswered, as a computer that went away would.
    private func serve(_ socket: TestSocket, button: String = "Archive", press: @escaping @Sendable () async -> Bool = { true }) {
        let task = Task {
            var seen = 0
            while !Task.isCancelled {
                let texts = socket.texts
                for text in texts.dropFirst(seen) {
                    guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { continue }
                    switch frame["kind"] as? String {
                    case PhoneToolWire.list:
                        try? await socket.send(text: PhoneToolWire.encode(["kind": PhoneToolWire.listResult, "id": id, "tools": [[String: Any]]()]))
                    case PhoneToolWire.call:
                        let name = frame["name"] as? String ?? ""
                        if name == "desktop_press", await press() == false { continue }
                        let reply = name == "desktop_read" ? Self.tree(button: button) : "ok"
                        let result: [String: Any] = ["content": [["type": "text", "text": reply]], "isError": false]
                        try? await socket.send(text: PhoneToolWire.encode(["kind": PhoneToolWire.callResult, "id": id, "result": result]))
                    default: break
                    }
                }
                seen = texts.count
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        answering.append(task)
    }

    /// The names of the tool calls the made-up desktop app has received.
    private func calls(_ socket: TestSocket) -> [String] {
        socket.texts.compactMap(PhoneToolWire.decode).filter { $0["kind"] as? String == PhoneToolWire.call }.compactMap { $0["name"] as? String }
    }

    private func request(_ app: HostApp, _ token: String?, _ method: String, _ path: String, body: Data? = nil, type: String? = nil) async throws -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(app.server.port))\(path)")))
        request.httpMethod = method
        request.httpBody = body
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let type { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func say(_ app: HostApp, _ token: String, _ words: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["transcript": words])
        let started = try await request(app, token, "POST", "/v1/desktop-agent/start", body: body, type: "application/json")
        XCTAssertEqual(started.status, 202, "\(started.json)")
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    private func done(_ summary: String) -> [DesktopToolCall] { [DesktopToolCall(name: "done", args: ["summary": summary, "check": "gone"])] }
    private func press(_ name: String) -> [DesktopToolCall] { [DesktopToolCall(name: "press", args: ["id": "@\(name)"])] }

    // MARK: S1, S2, S3

    /// A request from a desktop app is acted on through that app's tool channel, for the first device and for a second one after it.
    func testARequestIsActedOnThroughTheDevicesToolChannelAndNeverOnTheServersComputer() async throws {
        let app = try await startHost()
        for round in 1...2 {
            let device = try await pair(app)
            let socket = try await open(app, device)
            serve(socket)
            agent?.model = { ScriptModel([self.press("Archive"), self.done("Archived the note.")]) }
            try await say(app, device.token, "archive the note")
            try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
            XCTAssertTrue(calls(socket).contains("desktop_read"), "round \(round): \(calls(socket))")
            XCTAssertTrue(calls(socket).contains("desktop_press"), "round \(round): \(calls(socket))")
            // The view shows the steps of the run and ends on the summary, then the helper settles back to idle.
            let views = try XCTUnwrap(app.api.desktopAgent?.runner.history)
            let finished = try XCTUnwrap(views.last { $0.mode == .finished }, "round \(round): \(views.map(\.mode))")
            XCTAssertEqual(finished.title, "Archived the note.")
            let working = views.filter { $0.mode == .working }
            XCTAssertTrue(working.contains { !$0.title.isEmpty || $0.label != nil || $0.target != nil }, "round \(round): the view shows the steps: \(working)")
            XCTAssertEqual(agent?.refusedCalls, 0, "no call reached the server's own computer")
            // The next device may start only when this run's owner is released.
            try await waitUntil("the owner is released") { app.api.desktopAgent?.owner == nil }
        }
    }

    func testTheViewIsForADeviceWithFullControlAndAnOpenToolChannelAndNotForAPhone() async throws {
        let app = try await startHost()
        let device = try await pair(app)
        let closed = try await request(app, device.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(closed.status, 403, "no tool channel yet")
        let socket = try await open(app, device)
        serve(socket)
        let view = try await request(app, device.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(view.status, 200, "\(view.json)")
        XCTAssertEqual(view.json["mode"] as? String, "idle")
        let phone = try await pair(app, kind: .phone)
        let refused = try await request(app, phone.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(refused.status, 403)
    }

    /// The view carries how many earlier requests the next one remembers, and "New desktop conversation" forgets them. A phone has no such right.
    func testTheViewCountsTheEarlierRequestsAndNewConversationForgetsThem() async throws {
        let app = try await startHost()
        let device = try await pair(app)
        let socket = try await open(app, device)
        serve(socket)
        let fresh = try await request(app, device.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(fresh.json["earlierRequests"] as? Int, 0)
        agent?.model = { ScriptModel([self.press("Archive"), self.done("Archived the note.")]) }
        try await say(app, device.token, "archive the note")
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        try await waitUntil("the owner is released") { app.api.desktopAgent?.owner == nil }
        let after = try await request(app, device.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(after.json["earlierRequests"] as? Int, 1)

        let phone = try await pair(app, kind: .phone)
        let refused = try await request(app, phone.token, "POST", "/v1/desktop-agent/new-conversation")
        XCTAssertEqual(refused.status, 403, "the same refusal as the other desktop-agent routes")
        let unpaired = try await request(app, nil, "POST", "/v1/desktop-agent/new-conversation")
        XCTAssertNotEqual(unpaired.status, 200)
        XCTAssertEqual(app.api.desktopAgent?.runner.agent.earlierRequests, 1, "the refused calls forgot nothing")

        let cleared = try await request(app, device.token, "POST", "/v1/desktop-agent/new-conversation")
        XCTAssertEqual(cleared.status, 200, "\(cleared.json)")
        XCTAssertEqual(app.api.desktopAgent?.runner.agent.earlierRequests, 0)
        let again = try await request(app, device.token, "GET", "/v1/desktop-agent")
        XCTAssertEqual(again.json["earlierRequests"] as? Int, 0)
    }

    // MARK: S5

    /// No voice key and no speech model on this computer: the request ends with the sentence that says what to do, and no tool is called.
    func testARecordingWithNoSpeechModelAndNoVoiceKeyEndsWithTheSentenceAndCallsNoTool() async throws {
        try XCTSkipIf(OnDeviceSpeech.shared.engine != nil, "another test installed a speech engine")
        // A host with no speech helper keeps the config as the user wrote it. On a host that has the helper, no voice key makes this the default.
        ConfigStore.shared.update { $0.voice.provider = .onDevice }
        let app = try await startHost { ScriptModel([self.done("never")]) }
        let device = try await pair(app)
        let socket = try await open(app, device)
        serve(socket)
        let clip = WAV.encode((0..<16_000).map { Int16(8_000 * sin(Double($0) / 8)) })
        let started = try await request(app, device.token, "POST", "/v1/desktop-agent/start", body: clip, type: "audio/wav")
        XCTAssertEqual(started.status, 202, "\(started.json)")
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        let views = try XCTUnwrap(app.api.desktopAgent?.runner.history)
        let failed = try XCTUnwrap(views.last { $0.mode == .failed }, "\(views.map(\.mode))")
        XCTAssertEqual(failed.card?.text, DesktopHostSpeech.missingModel)
        XCTAssertEqual(calls(socket), [], "no tool is called")
    }

    // MARK: S6

    /// The owner's key pauses the run, another device gets 409, and two Esc presses stop it.
    func testTheOwnersInputPausesAndStopsTheRunAndAnotherDeviceGets409() async throws {
        let app = try await startHost { WaitingModel() }
        let owner = try await pair(app)
        serve(try await open(app, owner))
        let other = try await pair(app)
        serve(try await open(app, other))
        try await say(app, owner.token, "wait for me")
        try await waitUntil("the run works") { app.api.desktopAgent?.runner.view.mode == .working }

        let key = try JSONSerialization.data(withJSONObject: ["event": "key"])
        let refused = try await request(app, other.token, "POST", "/v1/desktop-agent/input", body: key, type: "application/json")
        XCTAssertEqual(refused.status, 409, "\(refused.json)")
        XCTAssertEqual(app.api.desktopAgent?.runner.view.mode, .working, "another device changes nothing")

        let paused = try await request(app, owner.token, "POST", "/v1/desktop-agent/input", body: key, type: "application/json")
        XCTAssertEqual(paused.status, 200, "\(paused.json)")
        try await waitUntil("the run pauses") { app.api.desktopAgent?.runner.view.mode == .paused }
        let resumed = try await request(app, owner.token, "POST", "/v1/desktop-agent/resume")
        XCTAssertEqual(resumed.status, 200)

        // A pointer move of the user's pauses it too.
        let move = try JSONSerialization.data(withJSONObject: ["event": "mouse_moved", "distance": 500])
        let moved = try await request(app, owner.token, "POST", "/v1/desktop-agent/input", body: move, type: "application/json")
        XCTAssertEqual(moved.status, 200, "\(moved.json)")
        try await waitUntil("the run pauses again") { app.api.desktopAgent?.runner.view.mode == .paused }
        let resumedAgain = try await request(app, owner.token, "POST", "/v1/desktop-agent/resume")
        XCTAssertEqual(resumedAgain.status, 200)

        let twice = try JSONSerialization.data(withJSONObject: ["event": "esc_twice"])
        let stopped = try await request(app, owner.token, "POST", "/v1/desktop-agent/input", body: twice, type: "application/json")
        XCTAssertEqual(stopped.status, 200, "\(stopped.json)")
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        XCTAssertNotEqual(app.api.desktopAgent?.runner.view.mode, .working)
        XCTAssertEqual(agent?.refusedCalls, 0)
    }

    // MARK: S7

    /// A step that sends asks first. No press reaches the desktop app before the owner approves, and a denied step presses nothing.
    func testASendStepAsksAndPressesNothingUntilTheOwnerApproves() async throws {
        let app = try await startHost()
        let owner = try await pair(app)
        let socket = try await open(app, owner)
        serve(socket, button: "Send")

        agent?.model = { ScriptModel([self.press("Send"), self.done("Sent it.")]) }
        try await say(app, owner.token, "send it")
        try await waitUntil("the question shows") { app.api.desktopAgent?.runner.view.mode == .asking }
        XCTAssertFalse(calls(socket).contains("desktop_press"), "nothing pressed before the answer: \(calls(socket))")
        let approved = try await request(app, owner.token, "POST", "/v1/desktop-agent/approve")
        XCTAssertEqual(approved.status, 200)
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        XCTAssertEqual(calls(socket).filter { $0 == "desktop_press" }.count, 1, "\(calls(socket))")
        try await waitUntil("the owner is released") { app.api.desktopAgent?.owner == nil }

        agent?.model = { ScriptModel([self.press("Send"), self.done("Left it.")]) }
        try await say(app, owner.token, "send it again")
        try await waitUntil("the question shows again") { app.api.desktopAgent?.runner.view.mode == .asking }
        let denied = try await request(app, owner.token, "POST", "/v1/desktop-agent/deny")
        XCTAssertEqual(denied.status, 200)
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        XCTAssertEqual(calls(socket).filter { $0 == "desktop_press" }.count, 1, "a denied step presses nothing")
        XCTAssertEqual(agent?.refusedCalls, 0)
    }

    // MARK: S8

    /// The tool channel drops while a press is out: the run stops, the card says why and no call is sent again.
    func testTheRunStopsWhenTheToolChannelDropsAndSendsNoCallAgain() async throws {
        let app = try await startHost()
        let owner = try await pair(app)
        let socket = try await open(app, owner)
        serve(socket) { [weak socket] in
            await socket?.dropAndSettle()
            return false
        }
        agent?.model = { ScriptModel([self.press("Archive"), self.press("Archive"), self.done("Archived.")]) }
        try await say(app, owner.token, "archive it")
        try await XCTUnwrap(app.api.desktopAgent?.currentRun).value
        let view = try XCTUnwrap(app.api.desktopAgent?.runner.view)
        XCTAssertEqual(view.mode, .failed)
        XCTAssertTrue(view.card?.text.hasPrefix("The connection to Studio ") == true, "\(String(describing: view.card?.text))")
        XCTAssertTrue(view.card?.text.hasSuffix(" dropped, so the request stopped.") == true)
        XCTAssertEqual(calls(socket).filter { $0 == "desktop_press" }.count, 1, "no call is sent again: \(calls(socket))")
        XCTAssertEqual(agent?.refusedCalls, 0)
    }
}
