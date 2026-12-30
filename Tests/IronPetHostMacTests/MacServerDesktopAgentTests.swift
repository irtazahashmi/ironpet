import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetMacServer

/// The voice agent on the Mac server (S2, S4): the real wiring with idle adapters, no permission prompt and no model.
@MainActor
final class MacServerDesktopAgentTests: XCTestCase {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-agent-\(UUID().uuidString)")
        // `Paths.root` reads this once, so a test never touches the real folder.
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1) }
        return root
    }()

    private var host: HostApp?
    /// The lines the host wrote to its log.
    private var logged: [String] = []

    override func setUp() async throws {
        _ = Self.root
        logged = []
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        ConfigStore.shared.update { $0.desktopControl = Config.DesktopControl(enabled: true) }
    }

    override func tearDown() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        ConfigStore.shared.update { $0.desktopControl = Config.DesktopControl() }
    }

    /// A model that thinks until the task is stopped, so a task is running while the test talks to it.
    private final class WaitingProvider: DesktopModelProvider, @unchecked Sendable {
        var name = "Waiting model"
        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            for _ in 0..<3000 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return DesktopTurn(text: "Nothing to do.", calls: [], stopReason: "end_turn", headers: 0.01, firstCall: nil, total: 0.03)
        }
    }

    private func start(provider: DesktopModelProvider? = nil) async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Agent host", autoAllowPairing: true))
        var deps = MacServerDesktopAgent.Dependencies()
        deps.ax = IdleDesktopAX(granted: provider != nil)
        deps.opener = IdleDesktopOpener()
        deps.capturer = IdleDesktopCapturer()
        deps.clipboard = IdleDesktopClipboard()
        deps.recorder = IdleDesktopRecorder()
        deps.feed = nil
        deps.watchInput = false
        deps.locked = { false }
        deps.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        deps.log = { [weak self] line in self?.logged.append(line) }
        if let provider { deps.provider = { provider } }
        app.add(MacServerDesktopAgent.hostExtension(capture: MacServerCapture(), dependencies: deps))
        try await app.start()
        host = app
        return app
    }

    private func token(_ app: HostApp, kind: SyncPeerKind = .windows) async throws -> String {
        try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "A device", nodeID: nil, kind: kind,
                              pollInterval: .milliseconds(50)).run().token
    }

    private func call(_ app: HostApp, _ token: String?, _ method: String, _ path: String, body: Data? = nil, type: String? = nil) async throws -> (status: Int, json: [String: Any]) {
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        request.httpBody = body
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let type { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    // MARK: S2

    func testOnlyTheDesktopAppOnThisComputerReachesTheVoiceAgent() async throws {
        let app = try await start()
        let none = try await call(app, nil, "GET", "/v1/desktop-agent")
        XCTAssertEqual(none.status, 401)
        let phone = try await token(app, kind: .phone)
        for (method, path) in [("GET", "/v1/desktop-agent"), ("POST", "/v1/desktop-agent/approve"), ("POST", "/v1/desktop-agent/stop")] {
            let reply = try await call(app, phone, method, path)
            XCTAssertEqual(reply.status, 403, "\(method) \(path) for a phone")
        }
        let desktop = try await token(app)
        let state = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertEqual(state.status, 200, "\(state.json)")
        XCTAssertEqual(state.json["mode"] as? String, "idle")
        XCTAssertEqual(state.json["look"] as? String, "off")
    }

    // MARK: Desktop mode

    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    func testDesktopModeTurnsOnShowsInTheViewAndTurnsOffForTheClientsReasons() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let on = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["on": true]), type: "application/json")
        XCTAssertEqual(on.status, 200, "\(on.json)")
        XCTAssertEqual(on.json["on"] as? Bool, true)
        let view = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertEqual(view.json["mode_on"] as? Bool, true)
        XCTAssertEqual(view.json["mode"] as? String, "listening")

        let unknown = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["on": false, "reason": "bogus"]), type: "application/json")
        XCTAssertEqual(unknown.status, 400)
        let missing = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["reason": "shortcut"]), type: "application/json")
        XCTAssertEqual(missing.status, 400)
        XCTAssertEqual(app.api.desktopAgent?.runner.modeOn, true, "a refused reason leaves the mode on")

        let off = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["on": false, "reason": "esc-twice"]), type: "application/json")
        XCTAssertEqual(off.status, 200, "\(off.json)")
        XCTAssertEqual(off.json["on"] as? Bool, false)
        let after = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertEqual(after.json["mode_on"] as? Bool, false)
        XCTAssertNil(after.json["card"], "the user's own off shows no card")
    }

    func testDesktopModeIsRefusedWhileDesktopControlIsOffAndForAPhone() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let phone = try await token(app, kind: .phone)
        let body = try json(["on": true])
        let refused = try await call(app, phone, "POST", "/v1/desktop-agent/mode", body: body, type: "application/json")
        XCTAssertEqual(refused.status, 403)
        ConfigStore.shared.update { $0.desktopControl.enabled = false }
        let off = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: body, type: "application/json")
        XCTAssertEqual(off.status, 503, "\(off.json)")
        XCTAssertEqual(app.api.desktopAgent?.runner.modeOn, false)
    }

    // MARK: Start phrase, speech to text and triggers (feat 1326)

    /// A speech server that answers every upload and remembers the address it was asked at.
    private final class FakeSpeechServer: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var urls: [URL] = []
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "speech.example.test" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.urls.append(request.url!)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"text":"open my calendar"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testTheSettingsSectionCarriesTheSpeechChoiceAndTheVoiceSettingsFlagAndAPatchChangesOnlyTheAgentsChoice() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let before = try await call(app, desktop, "GET", "/v1/settings")
        var section = try XCTUnwrap(before.json["desktopControl"] as? [String: Any])
        XCTAssertEqual(section["voiceSettings"] as? Bool, true)
        XCTAssertEqual((section["speech"] as? [String: Any])?["provider"] as? String, "onDevice")
        let voiceBefore = ConfigStore.shared.config.voice
        let patch = try JSONSerialization.data(withJSONObject: ["desktopControl": ["wakeWord": true,
            "speech": ["provider": "server", "baseUrl": "https://speech.example.test/v1", "model": "made-up-model"]]])
        let reply = try await call(app, desktop, "PATCH", "/v1/settings", body: patch, type: "application/json")
        XCTAssertEqual(reply.status, 200, "\(reply.json)")
        section = try XCTUnwrap(reply.json["desktopControl"] as? [String: Any])
        XCTAssertEqual(section["wakeWord"] as? Bool, true)
        let speech = try XCTUnwrap(section["speech"] as? [String: Any])
        XCTAssertEqual(speech["provider"] as? String, "server")
        XCTAssertEqual(speech["baseUrl"] as? String, "https://speech.example.test/v1")
        XCTAssertEqual(speech["model"] as? String, "made-up-model")
        XCTAssertEqual(ConfigStore.shared.config.voice, voiceBefore, "Voice keeps its own choice")
        let bad = try JSONSerialization.data(withJSONObject: ["desktopControl": ["speech": ["provider": "cloud"]]])
        let refused = try await call(app, desktop, "PATCH", "/v1/settings", body: bad, type: "application/json")
        XCTAssertEqual(refused.status, 400)
        ConfigStore.shared.update { $0.desktopControl.wakeWord = false }
    }

    func testTheAgentsSpeechGoesToItsOwnServerAndAWrongAddressFailsWithoutAnotherEngine() async throws {
        URLProtocol.registerClass(FakeSpeechServer.self)
        defer { URLProtocol.unregisterClass(FakeSpeechServer.self) }
        FakeSpeechServer.urls = []
        let voice = VoiceKey(store: InMemorySecretStore())
        var control = Config.DesktopControl(enabled: true)
        control.speech = DesktopSpeechChoice(provider: .server, baseUrl: "https://speech.example.test/v1", model: "made-up-model")
        let text = try await MacServerDesktopAgent.transcribe(Data(count: 64), config: control, voiceKey: voice)
        XCTAssertEqual(text, "open my calendar")
        XCTAssertEqual(FakeSpeechServer.urls.map(\.absoluteString), ["https://speech.example.test/v1/audio/transcriptions"])

        FakeSpeechServer.urls = []
        control.speech?.baseUrl = "speech.example.test/v1"
        do {
            _ = try await MacServerDesktopAgent.transcribe(Data(count: 64), config: control, voiceKey: voice)
            XCTFail("a server address with no scheme must fail")
        } catch let error as DesktopAgentRunnerError {
            XCTAssertEqual(error, .failed("The speech server address needs http:// or https:// at the start: speech.example.test/v1"))
        }
        XCTAssertTrue(FakeSpeechServer.urls.isEmpty, "no request, and the on-device engine is never used for a server choice")
    }

    func testTheTriggerRoutesListSwitchAndRemoveTriggersForTheDesktopAppOnly() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let phone = try await token(app, kind: .phone)
        let store = DesktopTriggerRules(file: nil)
        app.api.desktop?.triggerStore = store
        let none = try await call(app, nil, "GET", "/v1/desktop-agent/triggers")
        XCTAssertEqual(none.status, 401)
        let refused = try await call(app, phone, "GET", "/v1/desktop-agent/triggers")
        XCTAssertEqual(refused.status, 403)
        let empty = try await call(app, desktop, "GET", "/v1/desktop-agent/triggers")
        XCTAssertEqual(empty.status, 200)
        XCTAssertEqual((empty.json["triggers"] as? [Any])?.count, 0)

        store.save(DesktopTriggerRule(trigger: .phrase("ship it"), action: .press("Send"), app: "com.example.mail", appName: "Mail", lasts: .always, sends: true))
        let listed = try await call(app, desktop, "GET", "/v1/desktop-agent/triggers")
        let row = try XCTUnwrap((listed.json["triggers"] as? [[String: Any]])?.first)
        let id = try XCTUnwrap(row["id"] as? String)
        XCTAssertEqual(row["line"] as? String, "Say \"ship it\" in Mail: press Send. Kept until you remove it.")
        XCTAssertEqual(row["enabled"] as? Bool, true)

        let off = try await call(app, desktop, "POST", "/v1/desktop-agent/triggers/\(id)", body: Data(#"{"enabled":false}"#.utf8), type: "application/json")
        XCTAssertEqual(off.status, 200, "\(off.json)")
        XCTAssertFalse(store.rules[0].enabled)
        XCTAssertNil(store.match(DesktopTriggerEvent(.phrase("ship it"), at: Date()), app: "com.example.mail"), "switched off, it does not run")

        let unknown = UUID().uuidString
        let missing = try await call(app, desktop, "POST", "/v1/desktop-agent/triggers/\(unknown)", body: Data(#"{"enabled":true}"#.utf8), type: "application/json")
        XCTAssertEqual(missing.status, 404)
        let missingDelete = try await call(app, desktop, "DELETE", "/v1/desktop-agent/triggers/\(unknown)")
        XCTAssertEqual(missingDelete.status, 404)

        let removed = try await call(app, desktop, "DELETE", "/v1/desktop-agent/triggers/\(id)")
        XCTAssertEqual(removed.status, 200)
        XCTAssertTrue(store.rules.isEmpty)
    }

    // MARK: The Helper log route (feat 1325, S7)

    func testTheHelperLogListsTheRequestsOfTheLastHourForTheDesktopAppOnly() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let phone = try await token(app, kind: .phone)
        let none = try await call(app, nil, "GET", "/v1/desktop-agent/log")
        XCTAssertEqual(none.status, 401)
        let refused = try await call(app, phone, "GET", "/v1/desktop-agent/log")
        XCTAssertEqual(refused.status, 403)
        let empty = try await call(app, desktop, "GET", "/v1/desktop-agent/log")
        XCTAssertEqual(empty.status, 200)
        XCTAssertEqual((empty.json["rows"] as? [Any])?.count, 0)

        let activity = try XCTUnwrap(app.api.desktop?.activity)
        let now = Date()
        activity.start(request: "open the notes app", source: .voice, at: now.addingTimeInterval(-600))
        activity.finish(kind: .done, summary: "Opened Notes.", at: now.addingTimeInterval(-590))
        activity.start(request: "rename every file", source: .chat, at: now.addingTimeInterval(-30))
        activity.finish(kind: .stopped, summary: "Stopped.", at: now.addingTimeInterval(-20))
        let reply = try await call(app, desktop, "GET", "/v1/desktop-agent/log")
        XCTAssertEqual(reply.status, 200, "\(reply.json)")
        let rows = try XCTUnwrap(reply.json["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map { $0["words"] as? String }, ["rename every file", "open the notes app"], "newest first")
        XCTAssertEqual(rows.map { $0["ending"] as? String }, ["Stopped", "Done"])
        for row in rows {
            XCTAssertNotNil(row["steps"] as? [String])
            XCTAssertNotNil(row["ago"] as? String)
            XCTAssertNotNil(row["id"] as? String)
        }
    }

    func testARequestPublishesEventsAndReadsBackAsAView() async throws {
        let app = try await start()
        let desktop = try await token(app)
        var revisions: [Int] = []
        let subscription = app.api.events.subscribe { event in
            if event.kind == .desktopAgentChanged, let id = event.id.flatMap(Int.init) { revisions.append(id) }
        }
        defer { subscription.cancel() }
        let listening = try await call(app, desktop, "POST", "/v1/desktop-agent/listening")
        XCTAssertEqual(listening.status, 200)
        let current = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertEqual(current.json["mode"] as? String, "listening")

        let started = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: Data("open the notes app".utf8), type: "audio/wav")
        XCTAssertEqual(started.status, 202, "\(started.json)")
        let run = try XCTUnwrap(app.api.desktopAgent?.currentRun)
        await run.value
        // Accessibility is off for the idle adapter, so the request ends on a failure card, and the helper hides after its hold.
        let looks = app.api.desktopAgent?.runner.history.map(\.look) ?? []
        XCTAssertEqual(looks.first, .listening)
        XCTAssertTrue(looks.contains(.gotIt), "\(looks)")
        XCTAssertTrue(looks.contains(.failed), "\(looks)")
        XCTAssertGreaterThan(revisions.count, 3)
        XCTAssertEqual(revisions, revisions.sorted(), "the events carry growing revisions")
        let view = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertEqual(view.json["revision"] as? Int, revisions.last)
    }

    func testAStartWhileDesktopControlIsOffIsUnavailable() async throws {
        ConfigStore.shared.update { $0.desktopControl.enabled = false }
        let app = try await start()
        let desktop = try await token(app)
        let reply = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: Data("{\"transcript\":\"scroll down\"}".utf8), type: "application/json")
        XCTAssertEqual(reply.status, 503, "\(reply.json)")
    }

    func testAnEmptyStartIsRefused() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let reply = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: Data("{\"transcript\":\"  \"}".utf8), type: "application/json")
        XCTAssertEqual(reply.status, 400, "\(reply.json)")
    }

    // MARK: Ink, chip, flame spot and wake

    func testTheInkAndTheChipAreReadAsPartsAndTheXRoutesClearAndStop() async throws {
        let app = try await start()
        let desktop = try await token(app)
        var parts: [String] = []
        let subscription = app.api.events.subscribe { event in
            if event.kind == .desktopAgentChanged, let part = event.part { parts.append(part) }
        }
        defer { subscription.cancel() }
        let runner = try XCTUnwrap(app.api.desktopAgent?.runner)
        runner.drawing([DesktopDrawShape(kind: .box, rect: DesktopRect(x: 1, y: 2, width: 30, height: 40))], message: "Here",
                       window: DesktopRect(x: 0, y: 0, width: 500, height: 400), app: "Notes")
        XCTAssertEqual(parts, ["ink"])
        let ink = try await call(app, desktop, "GET", "/v1/desktop-agent?part=ink")
        XCTAssertEqual((ink.json["ink"] as? [String: Any])?["message"] as? String, "Here")
        XCTAssertNil(ink.json["mode"], "the ink part holds nothing else")
        let state = try await call(app, desktop, "GET", "/v1/desktop-agent?part=state")
        XCTAssertEqual(state.json["mode"] as? String, "idle")
        XCTAssertNil(state.json["ink"], "the state part leaves the ink out")
        let all = try await call(app, desktop, "GET", "/v1/desktop-agent")
        XCTAssertNotNil(all.json["ink"])
        let bad = try await call(app, desktop, "GET", "/v1/desktop-agent?part=nope")
        XCTAssertEqual(bad.status, 400)

        // The x on the message with a mark left removes the message. Without marks left the ink ends.
        let message = try await call(app, desktop, "POST", "/v1/desktop-agent/ink/clear", body: Data("{\"message_only\":true}".utf8), type: "application/json")
        XCTAssertEqual(message.status, 200)
        XCTAssertNil(runner.view.ink?.message)
        XCTAssertNotNil(runner.view.ink)
        let cleared = try await call(app, desktop, "POST", "/v1/desktop-agent/ink/clear")
        XCTAssertEqual(cleared.status, 200)
        XCTAssertNil(runner.view.ink)
        XCTAssertEqual(parts, ["ink", "ink", "ink"])

        // The chip's x stops the task through its own route.
        let stopped = try await call(app, desktop, "POST", "/v1/desktop-agent/task/stop")
        XCTAssertEqual(stopped.status, 200)
        let phone = try await token(app, kind: .phone)
        for path in ["/v1/desktop-agent/ink/clear", "/v1/desktop-agent/task/stop", "/v1/desktop-agent/flame-home"] {
            let refused = try await call(app, phone, "POST", path)
            XCTAssertEqual(refused.status, 403, path)
        }
    }

    /// S5 of the input watch: `POST /v1/desktop-agent/input` for a phone, with no run, from another device while one owns the run, and a bad event.
    func testTheInputRouteRefusesAPhoneAnotherDeviceAndABadEventAndAnswers204WithNoRun() async throws {
        let app = try await start()
        let phone = try await token(app, kind: .phone)
        let body = try json(["event": "key"])
        let refused = try await call(app, phone, "POST", "/v1/desktop-agent/input", body: body, type: "application/json")
        XCTAssertEqual(refused.status, 403, "a phone")
        let first = try await token(app)
        let idle = try await call(app, first, "POST", "/v1/desktop-agent/input", body: body, type: "application/json")
        XCTAssertEqual(idle.status, 204, "no run: nothing changes")
        let bad = try await call(app, first, "POST", "/v1/desktop-agent/input", body: try json(["event": "typed"]), type: "application/json")
        XCTAssertEqual(bad.status, 400)
        let negative = try await call(app, first, "POST", "/v1/desktop-agent/input", body: try json(["event": "mouse_moved", "distance": -4]), type: "application/json")
        XCTAssertEqual(negative.status, 400)
        // The first device owns the agent now. Another device gets 409, and the owner on the server's own computer gets 204: its input is
        // watched by the server's own monitor.
        let listening = try await call(app, first, "POST", "/v1/desktop-agent/listening")
        XCTAssertEqual(listening.status, 200)
        let second = try await token(app)
        let other = try await call(app, second, "POST", "/v1/desktop-agent/input", body: body, type: "application/json")
        XCTAssertEqual(other.status, 409, "\(other.json)")
        let mine = try await call(app, first, "POST", "/v1/desktop-agent/input", body: body, type: "application/json")
        XCTAssertEqual(mine.status, 204)
    }

    func testTheInputMonitorRunsWhileARequestRunsAndWhileInkShowsWithTheAgentIdle() {
        XCTAssertFalse(MacServerDesktopAgent.watchesInput(idle: true, inkShowing: false), "idle with nothing drawn: no monitor")
        XCTAssertTrue(MacServerDesktopAgent.watchesInput(idle: true, inkShowing: true), "a scroll must clear the ink after the request")
        XCTAssertTrue(MacServerDesktopAgent.watchesInput(idle: false, inkShowing: false))
        XCTAssertTrue(MacServerDesktopAgent.watchesInput(idle: false, inkShowing: true))
    }

    func testTheStopRouteTakesAReasonAndNoBodyStaysTheShortcut() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let plain = try await call(app, desktop, "POST", "/v1/desktop-agent/stop")
        XCTAssertEqual(plain.status, 200)
        let esc = try await call(app, desktop, "POST", "/v1/desktop-agent/stop", body: Data("{\"by\":\"esc\"}".utf8), type: "application/json")
        XCTAssertEqual(esc.status, 200)
        XCTAssertEqual(esc.json["stopped"] as? Bool, true)
    }

    func testTheFlamesRestingSpotIsSavedInTheSettingAndReadBack() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let saved = try await call(app, desktop, "POST", "/v1/desktop-agent/flame-home",
                                   body: Data("{\"display_id\":\"AAAA-1\",\"x\":0.25,\"y\":1.5}".utf8), type: "application/json")
        XCTAssertEqual(saved.status, 200, "\(saved.json)")
        XCTAssertEqual(ConfigStore.shared.config.desktopControl.flameHome, DesktopFlameHome(displayID: "AAAA-1", x: 0.25, y: 1))
        let read = try await call(app, desktop, "GET", "/v1/desktop-agent")
        let home = try XCTUnwrap(read.json["flame_home"] as? [String: Any])
        XCTAssertEqual(home["display_id"] as? String, "AAAA-1")
        XCTAssertEqual(home["y"] as? Double, 1)
        let invalid = try await call(app, desktop, "POST", "/v1/desktop-agent/flame-home", body: Data("{\"x\":0.5}".utf8), type: "application/json")
        XCTAssertEqual(invalid.status, 400)
        let cleared = try await call(app, desktop, "POST", "/v1/desktop-agent/flame-home", body: Data("{\"clear\":true}".utf8), type: "application/json")
        XCTAssertEqual(cleared.status, 200)
        XCTAssertNil(ConfigStore.shared.config.desktopControl.flameHome)
    }

    func testTheWakeWordsFirstRequestStartsTheAgentOnlyWhenDesktopWakeSaysSo() async throws {
        ConfigStore.shared.update { $0.desktopControl = Config.DesktopControl(enabled: true, wakeWord: true) }
        let app = try await start()
        let desktop = try await token(app)
        let post = { (text: String) in
            try await self.call(app, desktop, "POST", "/v1/desktop-agent/start", body: try JSONSerialization.data(withJSONObject: ["text": text]), type: "application/json")
        }
        let started = try await post("open my calendar")
        XCTAssertEqual(started.status, 200, "\(started.json)")
        XCTAssertEqual(started.json["handled"] as? Bool, true)
        let run = try XCTUnwrap(app.api.desktopAgent?.currentRun)
        await run.value
        // Only the phrase: the mode is on, and nothing starts.
        let bare = try await post("  ")
        XCTAssertEqual(bare.json["handled"] as? Bool, true)
        // Desktop control off: a refusal, and the caller goes on with the chat.
        ConfigStore.shared.update { $0.desktopControl.enabled = false }
        app.api.desktopAgent?.runner.closeHelper()
        let refused = try await post("open my calendar")
        XCTAssertEqual(refused.status, 200)
        XCTAssertEqual(refused.json["handled"] as? Bool, false)
    }

    // MARK: S4

    func testTheServersAgentsGetTheDesktopToolsUnderTheSwiftAppsNames() async throws {
        _ = try await start()
        let token = try String(contentsOf: Paths.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try XCTUnwrap(Int(try String(contentsOf: Paths.portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        func post(_ message: [String: Any]) async throws -> [String: Any] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp")))
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: message)
            request.setValue(token, forHTTPHeaderField: "x-ironpet-token")
            let (data, _) = try await URLSession.shared.data(for: request)
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }
        let list = try await post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let names = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        for expected in ["desktop_do", "desktop_snapshot", "desktop_find", "desktop_press", "desktop_type", "desktop_key", "desktop_activity", "desktop_helper_stop"] {
            XCTAssertTrue(names.contains(expected), "\(expected) in \(names.filter { $0.hasPrefix("desktop") })")
        }
        XCTAssertFalse(names.contains { $0.contains("__desktop_") }, "no device prefix on the Mac server's own tools")
        // The tool is wired to the service, not only listed: the activity read answers from the agent's log.
        let reply = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "desktop_activity", "arguments": [String: Any]()]])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertEqual(result["isError"] as? Bool, false, text)
        XCTAssertTrue(text.contains("has not run a request"), text)
    }

    // MARK: Talking while a task runs (feat 1325)

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    private func clip(_ words: String) -> Data { Data(words.utf8) }

    /// S1: a stop word the user added stops a running task, and a wait word pauses it. Both come through the heard route.
    func testASentenceHeardDuringATaskStopsOrPausesItByItsFirstWords() async throws {
        let app = try await start(provider: WaitingProvider())
        let desktop = try await token(app)
        let agent = try XCTUnwrap(app.api.desktopAgent)
        let patch = try await call(app, desktop, "PATCH", "/v1/settings",
                                   body: try json(["desktopControl": ["stopWords": ["stop", "halt"], "waitWords": ["hold on"]]]), type: "application/json")
        XCTAssertEqual(patch.status, 200, "\(patch.json)")
        try await waitUntil("the host applied the words") { DesktopInterruptWords.current.stop.contains("halt") }
        let on = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["on": true]), type: "application/json")
        XCTAssertEqual(on.status, 200)
        let started = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: try json(["transcript": "tidy the desktop"]), type: "application/json")
        XCTAssertEqual(started.status, 202, "\(started.json)")
        try await waitUntil("the task runs (state \(agent.runner.agent.state), view \(agent.runner.view.mode), \(agent.runner.view.title), \(agent.runner.view.card?.text ?? ""))") { agent.runner.agent.state == .thinking }

        let other = try await call(app, desktop, "POST", "/v1/desktop-agent/heard", body: clip("what a nice day"), type: "audio/wav")
        XCTAssertEqual(other.json["outcome"] as? String, "ignored", "\(other.json)")
        XCTAssertTrue(agent.runner.agent.isRunning)
        let paused = try await call(app, desktop, "POST", "/v1/desktop-agent/heard", body: clip("hold on"), type: "audio/wav")
        XCTAssertEqual(paused.json["outcome"] as? String, "paused", "\(paused.json)")
        XCTAssertEqual(agent.runner.agent.state, .paused)
        let stopped = try await call(app, desktop, "POST", "/v1/desktop-agent/heard", body: clip("halt, that's enough"), type: "audio/wav")
        XCTAssertEqual(stopped.json["outcome"] as? String, "stopped", "\(stopped.json)")
        try await waitUntil("the task ended") { !agent.runner.agent.isRunning }
        await agent.currentRun?.value
    }

    /// S4: the line the helper reads aloud is not a command when the microphone hears it back.
    func testTheHelpersOwnVoiceHeardDuringATaskIsDroppedAndTheTaskKeepsRunning() async throws {
        let app = try await start(provider: WaitingProvider())
        let desktop = try await token(app)
        let agent = try XCTUnwrap(app.api.desktopAgent)
        _ = try await call(app, desktop, "POST", "/v1/desktop-agent/mode", body: try json(["on": true]), type: "application/json")
        _ = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: try json(["transcript": "tidy the desktop"]), type: "application/json")
        try await waitUntil("the task runs") { agent.runner.agent.state == .thinking }
        let line = "Stop the music when the song ends"
        agent.runner.agent.echo.began(line)
        let heard = try await call(app, desktop, "POST", "/v1/desktop-agent/heard", body: clip(line), type: "audio/wav")
        XCTAssertEqual(heard.json["outcome"] as? String, "own_voice", "\(heard.json)")
        XCTAssertTrue(agent.runner.agent.isRunning)
        _ = try await call(app, desktop, "POST", "/v1/desktop-agent/stop")
        await agent.currentRun?.value
    }

    func testTheHeardAndSpeechRoutesAreForTheDesktopAppOnThisComputerOnly() async throws {
        let app = try await start()
        let phone = try await token(app, kind: .phone)
        let desktop = try await token(app)
        for path in ["/v1/desktop-agent/heard", "/v1/desktop-agent/speech/1", "/v1/desktop-agent/speech/1/ended"] {
            let none = try await call(app, nil, "POST", path)
            XCTAssertEqual(none.status, 401, path)
            let refused = try await call(app, phone, "POST", path, body: clip("stop"), type: "audio/wav")
            XCTAssertEqual(refused.status, 403, path)
        }
        let idle = try await call(app, desktop, "POST", "/v1/desktop-agent/heard", body: clip("stop"), type: "audio/wav")
        XCTAssertEqual(idle.status, 200)
        XCTAssertEqual(idle.json["outcome"] as? String, "ignored", "with no task there is nothing to stop")
        let unknown = try await call(app, desktop, "POST", "/v1/desktop-agent/speech/7")
        XCTAssertEqual(unknown.status, 404, "a line the view never had")
        let bad = try await call(app, desktop, "POST", "/v1/desktop-agent/speech/seven")
        XCTAssertEqual(bad.status, 400)
        let ended = try await call(app, desktop, "POST", "/v1/desktop-agent/speech/7/ended")
        XCTAssertEqual(ended.status, 200)
    }

    /// A line of the view is spoken with the saved voice and the speech route answers its audio. With no speech engine the route says so.
    func testTheViewsLineToSpeakHasAnAudioRouteAndTheEndedRouteClosesItsEchoWindow() async throws {
        ConfigStore.shared.update { $0.desktopControl.speakReplies = true; $0.speech.model = "mlx-community/Kokoro-82M-bf16" }
        defer { ConfigStore.shared.update { $0.speech = Config.Speech() } }
        let app = try await start()
        let desktop = try await token(app)
        let agent = try XCTUnwrap(app.api.desktopAgent)
        _ = try await call(app, desktop, "POST", "/v1/desktop-agent/start", body: try json(["transcript": "tidy the desktop"]), type: "application/json")
        await agent.currentRun?.value
        let view = try await call(app, desktop, "GET", "/v1/desktop-agent")
        let speak = try XCTUnwrap(view.json["speak"] as? [String: Any], "\(view.json)")
        let id = try XCTUnwrap(speak["id"] as? Int)
        XCTAssertFalse((speak["text"] as? String ?? "").isEmpty)
        XCTAssertTrue(agent.runner.agent.echo.isSpeaking, "the line counts as playing from the moment the view carries it")
        let audio = try await call(app, desktop, "POST", "/v1/desktop-agent/speech/\(id)")
        XCTAssertEqual(audio.status, 200, "\(audio.json)")
        XCTAssertNotNil(audio.json["chunks"] as? [String])
        let ended = try await call(app, desktop, "POST", "/v1/desktop-agent/speech/\(id)/ended")
        XCTAssertEqual(ended.status, 200)
        XCTAssertFalse(agent.runner.agent.echo.isSpeaking)
    }

    /// S1: a patch of the words reaches `DesktopInterruptWords.current` on the host and writes its change line, counts only.
    func testAPatchOfTheWordListsSetsTheHostsWordsAndWritesTheChangeLine() async throws {
        let app = try await start()
        let desktop = try await token(app)
        let published = try await call(app, desktop, "GET", "/v1/settings")
        let section = try XCTUnwrap(published.json["desktopControl"] as? [String: Any])
        XCTAssertEqual(section["talkDuringTask"] as? Bool, true, "a client tells a server that has the heard route by this flag")
        XCTAssertEqual(section["stopWords"] as? [String], DesktopInterruptWords.defaults.stop)
        let patch = try await call(app, desktop, "PATCH", "/v1/settings",
                                   body: try json(["desktopControl": ["stopWords": ["Halt!", "stop"], "waitWords": ["hold on", "one sec"], "speakReplies": true]]),
                                   type: "application/json")
        XCTAssertEqual(patch.status, 200, "\(patch.json)")
        try await waitUntil("the host applied the words") { DesktopInterruptWords.current.stop.contains("halt") }
        XCTAssertEqual(DesktopInterruptWords.current, DesktopInterruptWords.Lists(stop: ["halt", "stop"], wait: ["hold on", "one sec"]))
        XCTAssertEqual(logged, ["Interrupt words changed: stop words 2, wait words 2."])
        XCTAssertTrue(ConfigStore.shared.config.desktopControl.speakReplies)
        for bad in [["stopWords": "stop"], ["waitWords": Array(repeating: "x", count: 21)], ["speakReplies": "yes"]] as [[String: Any]] {
            let refused = try await call(app, desktop, "PATCH", "/v1/settings", body: try json(["desktopControl": bad]), type: "application/json")
            XCTAssertEqual(refused.status, 400, "\(bad)")
        }
        ConfigStore.shared.update { $0.desktopControl.speakReplies = false }
    }
}
