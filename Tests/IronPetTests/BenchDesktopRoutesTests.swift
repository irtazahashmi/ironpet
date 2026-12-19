import EventKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// Part BC: the `/test/desktop/*` routes of the bench copy (S657). They answer only in test mode, `hear` takes the same path as his
/// voice, and nothing they return holds the key.
@MainActor
final class BenchDesktopRoutesTests: XCTestCase {
    private func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }

    func testNothingAnswersWithoutTestMode() {
        var heard: [String] = []
        var routes = BenchDesktopRoutes(enabled: false)
        routes.hear = { heard.append($0) }
        for (method, path) in [("POST", "/test/desktop/hear"), ("GET", "/test/desktop/state"), ("GET", "/test/desktop/permissions"),
                               ("POST", "/test/desktop/answer"), ("POST", "/test/desktop/stop"), ("POST", "/test/desktop/config")] {
            let reply = json(routes.handle(method: method, path: path, body: ["text": "click Blue"]))
            XCTAssertEqual(reply["ok"] as? Bool, false, path)
            XCTAssertEqual(reply["error"] as? String, "the desktop test routes need --test-mode")
        }
        XCTAssertTrue(heard.isEmpty)
    }

    func testHearHandsTheTextToTheSentencePathAndAnEmptyTextIsRefused() {
        var heard: [String] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.hear = { heard.append($0) }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/hear", body: ["text": "click Blue"]))["ok"] as? Bool, true)
        XCTAssertEqual(heard, ["click Blue"])
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/hear", body: ["text": "  "]))["ok"] as? Bool, false)
        XCTAssertEqual(heard.count, 1)
    }

    func testTheStateRecordsWhenASentenceWasRecognisedAndWhenTheHelperWasStopped() async {
        let controller = DesktopAgentController(screen: NullScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { Config() })
        XCTAssertEqual(controller.benchState()["heardAt"] as? Double, 0)
        XCTAssertEqual(controller.benchState()["stoppedAt"] as? Double, 0)
        let before = Date().timeIntervalSince1970
        controller.benchHear("stop")
        XCTAssertGreaterThanOrEqual(controller.benchState()["heardAt"] as? Double ?? 0, before)
        controller.stop("test")
        XCTAssertGreaterThanOrEqual(controller.benchState()["stoppedAt"] as? Double ?? 0, before)
    }

    func testAnAutomatedSentenceHoldsEscLikeTheShortcutDoes() {
        // Esc is held from the moment the shortcut starts the microphone. The bench has no shortcut, so a sentence it hands in holds it.
        let controller = DesktopAgentController(screen: NullScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { Config() })
        XCTAssertEqual(controller.benchState()["escArmed"] as? Bool, false)
        controller.benchHear("click Blue")
        XCTAssertEqual(controller.benchState()["escArmed"] as? Bool, true)
    }

    func testTheKeyRoutePostsTheComboAndIsRefusedWithoutTestModeOrACombo() {
        var posted: [String] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.postKey = { posted.append($0); return true }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/key", body: ["combo": "esc"]))["ok"] as? Bool, true)
        XCTAssertEqual(posted, ["esc"])
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/key", body: [:]))["ok"] as? Bool, false)
        routes.postKey = { _ in false }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/key", body: ["combo": "nonsense"]))["ok"] as? Bool, false)
        var off = BenchDesktopRoutes(enabled: false)
        off.postKey = { posted.append($0); return true }
        XCTAssertEqual(json(off.handle(method: "POST", path: "/test/desktop/key", body: ["combo": "esc"]))["ok"] as? Bool, false)
        XCTAssertEqual(posted, ["esc"], "nothing is posted without test mode")
    }

    func testTheCalendarAccessRouteAsksOnceOnPostAndOnlyReportsOnGet() {
        var asks = 0
        var routes = BenchDesktopRoutes(enabled: true)
        routes.calendarAccess = { ask in if ask { asks += 1 }; return "notDetermined" }
        XCTAssertEqual(json(routes.handle(method: "GET", path: "/test/desktop/calendar-access", body: [:]))["status"] as? String, "notDetermined")
        XCTAssertEqual(asks, 0)
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/calendar-access", body: [:]))["ok"] as? Bool, true)
        XCTAssertEqual(asks, 1)
        var off = BenchDesktopRoutes(enabled: false)
        off.calendarAccess = { _ in asks += 1; return "x" }
        XCTAssertEqual(json(off.handle(method: "POST", path: "/test/desktop/calendar-access", body: [:]))["ok"] as? Bool, false)
        XCTAssertEqual(asks, 1, "nothing is asked without test mode")
    }

    func testTheCalendarSetupRouteCreatesTheBenchEventAndIsRefusedWithoutTestMode() {
        var titles: [String] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.calendarSetup = { titles.append($0); return ["ok": true, "start": "11:00"] }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/calendar-setup", body: [:]))["ok"] as? Bool, true)
        XCTAssertEqual(titles, ["Bench Meeting"])
        var off = BenchDesktopRoutes(enabled: false)
        off.calendarSetup = { titles.append($0); return ["ok": true] }
        XCTAssertEqual(json(off.handle(method: "POST", path: "/test/desktop/calendar-setup", body: [:]))["ok"] as? Bool, false)
        XCTAssertEqual(titles.count, 1)
    }

    func testThePointerRouteMovesThePointerAndIsRefusedWithoutTestModeOrACoordinate() {
        var moved: [CGPoint] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.movePointer = { moved.append($0); return true }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/pointer", body: ["x": 120.0, "y": 80]))["ok"] as? Bool, true)
        XCTAssertEqual(moved, [CGPoint(x: 120, y: 80)])
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/pointer", body: ["x": 1]))["ok"] as? Bool, false)
        var off = BenchDesktopRoutes(enabled: false)
        off.movePointer = { moved.append($0); return true }
        XCTAssertEqual(json(off.handle(method: "POST", path: "/test/desktop/pointer", body: ["x": 1, "y": 2]))["ok"] as? Bool, false)
        XCTAssertEqual(moved.count, 1, "nothing moves without test mode")
    }

    func testTheVoiceModelsRouteStartsTheDownloadOnPostAndOnlyReportsOnGet() {
        var starts = 0
        var routes = BenchDesktopRoutes(enabled: true)
        routes.voiceModels = { start in
            if start { starts += 1 }
            return ["transcription": "downloading", "ready": false]
        }
        let status = json(routes.handle(method: "GET", path: "/test/desktop/voice-models", body: [:]))
        XCTAssertEqual(status["ok"] as? Bool, true)
        XCTAssertEqual(status["transcription"] as? String, "downloading")
        XCTAssertEqual(starts, 0, "a read starts nothing")
        let started = json(routes.handle(method: "POST", path: "/test/desktop/voice-models", body: [:]))
        XCTAssertEqual(started["ok"] as? Bool, true)
        XCTAssertEqual(starts, 1)
        var off = BenchDesktopRoutes(enabled: false)
        off.voiceModels = { _ in starts += 1; return [:] }
        XCTAssertEqual(json(off.handle(method: "POST", path: "/test/desktop/voice-models", body: [:]))["ok"] as? Bool, false)
        XCTAssertEqual(starts, 1, "nothing downloads without test mode")
    }

    func testHearControllerSentenceReachesTheAgentPath() async {
        // The controller's entry is the one the open microphone uses: a sentence with nothing running is heard, not dropped.
        let controller = DesktopAgentController(screen: NullScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { Config() })
        controller.benchHear("click Blue")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(["none", "failure", "notice", "task", "question", "approval"].contains(controller.benchState()["card"] as? String ?? ""))
    }

    func testTheLogRouteReturnsTheHelperLogRowsAndTheStateNamesTheCardText() {
        var routes = BenchDesktopRoutes(enabled: true)
        routes.log = { [["words": "click Blue", "ending": "Done", "actions": ["click"], "steps": ["step 1"], "answer": "ok"]] }
        let reply = json(routes.handle(method: "GET", path: "/test/desktop/log", body: [:]))
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let rows = reply["rows"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.first?["words"] as? String, "click Blue")
        let controller = DesktopAgentController(screen: NullScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { Config() })
        XCTAssertEqual(controller.benchState()["cardText"] as? String, "")
    }

    func testOnlyAnAutomatedRunWithoutTheBenchKeyUsesTheIdleDesktopStubs() {
        XCTAssertTrue(BenchDesktopRoutes.usesIdleDesktop(testMode: true, benchKeyLoaded: false))
        XCTAssertFalse(BenchDesktopRoutes.usesIdleDesktop(testMode: true, benchKeyLoaded: true), "the bench copy reads and operates the real screen")
        XCTAssertFalse(BenchDesktopRoutes.usesIdleDesktop(testMode: false, benchKeyLoaded: false))
    }

    func testHearWavReadsTheFileAndRefusesAWrongFormat() throws {
        var samples: [Float] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.hearSamples = { samples = $0; return 1_800_000_000.25 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("benchwav-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
        func wav(rate: UInt32) -> Data {
            let data: [UInt8] = [0, 0x40, 0, 0xC0]
            var bytes: [UInt8] = []
            bytes += Array("RIFF".utf8)
            bytes += u32(UInt32(36 + data.count))
            bytes += Array("WAVE".utf8)
            bytes += Array("fmt ".utf8)
            bytes += u32(16)
            bytes += [1, 0, 1, 0]
            bytes += u32(rate)
            bytes += u32(rate * 2)
            bytes += [2, 0, 16, 0]
            bytes += Array("data".utf8)
            bytes += u32(UInt32(data.count))
            bytes += data
            return Data(bytes)
        }
        let good = folder.appendingPathComponent("good.wav"), bad = folder.appendingPathComponent("bad.wav")
        try wav(rate: 16_000).write(to: good)
        try wav(rate: 44_100).write(to: bad)
        let heard = json(routes.handle(method: "POST", path: "/test/desktop/hear-wav", body: ["path": good.path]))
        XCTAssertEqual(heard["ok"] as? Bool, true)
        XCTAssertEqual(heard["speechEndAt"] as? Double, 1_800_000_000.25, "the time the last voiced sample is fed, for the 1 s stop check")
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[0], 0.5, accuracy: 0.0001)
        XCTAssertEqual(samples[1], -0.5, accuracy: 0.0001)
        let wrong = json(routes.handle(method: "POST", path: "/test/desktop/hear-wav", body: ["path": bad.path]))
        XCTAssertEqual(wrong["ok"] as? Bool, false)
        XCTAssertTrue((wrong["error"] as? String ?? "").contains("16000 Hz, 16-bit, mono"))
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/hear-wav", body: ["path": "/nonexistent.wav"]))["ok"] as? Bool, false)
    }

    func testPermissionsReportsTheGrantsTheCalendarStatusAndWhetherAKeyIsLoadedButNeverAKey() {
        var routes = BenchDesktopRoutes(enabled: true)
        routes.permissions = { ["ax": true, "screen": true, "postEvent": true, "calendar": "notDetermined", "screenLocked": false] }
        routes.keyLoaded = { true }
        let data = routes.handle(method: "GET", path: "/test/desktop/permissions", body: [:])
        let reply = json(data)
        XCTAssertEqual(reply["ax"] as? Bool, true)
        XCTAssertEqual(reply["calendar"] as? String, "notDetermined")
        XCTAssertEqual(reply["screenLocked"] as? Bool, false)
        XCTAssertEqual(reply["keyLoaded"] as? Bool, true)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sk-ant"))
    }

    func testTheRealPermissionsHaveEveryField() {
        let reply = BenchPermissions.current()
        for key in ["ax", "screen", "postEvent", "calendar", "screenLocked", "priceDate", "pricedModel"] { XCTAssertNotNil(reply[key], key) }
        XCTAssertEqual(reply["pricedModel"] as? String, AnthropicDesktopProvider.defaultModel)
    }

    func testEveryCalendarStatusHasAName() {
        XCTAssertEqual(BenchPermissions.calendar(.notDetermined), "notDetermined")
        XCTAssertEqual(BenchPermissions.calendar(.denied), "denied")
        XCTAssertEqual(BenchPermissions.calendar(.restricted), "restricted")
        XCTAssertEqual(BenchPermissions.calendar(.fullAccess), "fullAccess")
        XCTAssertEqual(BenchPermissions.calendar(.writeOnly), "writeOnly")
    }

    func testAnswerStopStateAndConfigReachTheirHooks() {
        var answers: [Bool] = []
        var stopped = 0
        var routes = BenchDesktopRoutes(enabled: true)
        routes.answer = { answers.append($0) }
        routes.stop = { stopped += 1 }
        routes.state = { ["flame": "rest", "card": "none"] }
        routes.configure = { ["taskLimitDollars": ($0["taskLimitDollars"] as? Double) ?? 0] }
        _ = routes.handle(method: "POST", path: "/test/desktop/answer", body: ["yes": false])
        _ = routes.handle(method: "POST", path: "/test/desktop/answer", body: ["yes": true])
        _ = routes.handle(method: "POST", path: "/test/desktop/stop", body: [:])
        XCTAssertEqual(answers, [false, true])
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(json(routes.handle(method: "GET", path: "/test/desktop/state", body: [:]))["flame"] as? String, "rest")
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/config", body: ["taskLimitDollars": 2.0]))["taskLimitDollars"] as? Double, 2.0)
        XCTAssertEqual(json(routes.handle(method: "GET", path: "/test/desktop/nothing", body: [:]))["ok"] as? Bool, false)
    }

    func testTheCalendarRouteAsksForATitleAndAnswersWithTheStart() {
        var asked: [String] = []
        var routes = BenchDesktopRoutes(enabled: true)
        routes.calendarEvent = { asked.append($0); return ["found": true, "start": "15:00"] }
        XCTAssertEqual(json(routes.handle(method: "POST", path: "/test/desktop/calendar-event", body: [:]))["ok"] as? Bool, false)
        let reply = json(routes.handle(method: "POST", path: "/test/desktop/calendar-event", body: ["title": "Bench Meeting"]))
        XCTAssertEqual(reply["start"] as? String, "15:00")
        XCTAssertEqual(asked, ["Bench Meeting"])
    }

    func testTheStartIsHoursAndMinutesInTheGivenZone() {
        let zone = TimeZone(identifier: "Europe/Berlin")!
        let date = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC, 09:00 in Berlin
        XCTAssertEqual(BenchCalendar.clock(date, in: zone), "09:00")
        XCTAssertEqual(BenchCalendar.clock(date.addingTimeInterval(15 * 3600 + 5 * 60), in: zone), "00:05")
    }

    func testTheKeyIsNotInTheStateRoute() {
        let controller = DesktopAgentController(screen: NullScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { Config() })
        let state = controller.benchState()
        for key in ["modeOn", "running", "listening", "flame", "flameAtHome", "card", "chip", "effort"] { XCTAssertNotNil(state[key], key) }
        XCTAssertFalse(String(describing: state).contains("sk-ant"))
    }

    private final class NullScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }
}
