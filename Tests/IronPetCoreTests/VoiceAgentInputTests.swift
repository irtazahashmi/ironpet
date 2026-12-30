import XCTest
@testable import IronPetCore

/// The user's own mouse and keyboard on the computer a remote run acts on: what `POST /v1/desktop-agent/input` does (S1, S2, S4, S5).
@MainActor
final class VoiceAgentInputTests: XCTestCase {
    /// A model that thinks until the task is stopped, so a run is in progress while the test reports input.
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

    private var local: FakeScreen!
    private var agent: DesktopAgent!
    private var runner: DesktopAgentRunner!
    private var api: DesktopAgentAPI!
    private var phone: FakeDeviceCalls!

    override func setUp() async throws {
        try await super.setUp()
        local = FakeScreen()
        agent = DesktopAgent(screen: local, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { WaitingProvider() }
        var config = Config()
        config.desktopControl.enabled = true
        let store = ConfigStore(memory: config)
        runner = DesktopAgentRunner(agent: agent, config: { store.config })
        runner.sleeper = { seconds in
            if seconds >= DesktopAgentRunner.answerTimeout { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        }
        runner.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        api = DesktopAgentAPI(runner: runner, events: APIEventBus(), settings: SettingsAPI(store: store))
        api.makeRemoteScreen = { calls in DeviceDesktopScreen(device: calls) }
        phone = FakeDeviceCalls()
        phone.replies["desktop_read"] = DeviceDesktopReply(text: DeviceDesktopScreenTests.read)
    }

    override func tearDown() async throws {
        runner.stop(reason: "test over")
        try await super.tearDown()
    }

    private func caller(_ id: String, remote: Bool) -> DesktopAgentCaller {
        DesktopAgentCaller(deviceID: id, name: "Device \(id)", remote: remote ? phone : nil)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// Starts a run for device b, which acts on its computer, and waits until the model thinks.
    private func startRemoteRun() async throws {
        try api.start(transcript: "do something", caller: caller("b", remote: true))
        try await waitUntil("the run thinks") { self.agent.state == .thinking || self.agent.state == .acting }
    }

    // MARK: S1

    func testEachKindOfInputOfTheOwnersComputerPausesTheRun() async throws {
        let inputs: [DesktopAgentAPI.RemoteInput] = [.key, .mouseDown, .scroll, .mouseMoved(distance: 50)]
        for input in inputs {
            try await startRemoteRun()
            XCTAssertTrue(try api.input(input, caller: caller("b", remote: true)), "\(input)")
            XCTAssertEqual(agent.state, .paused, "\(input) pauses")
            XCTAssertEqual(runner.view.mode, .paused)
            runner.stop(reason: "next")
            try await waitUntil("released after \(input)") { self.api.owner == nil }
        }
    }

    func testASmallJostleOfThePointerDoesNotPauseButMovesAddUp() async throws {
        try await startRemoteRun()
        XCTAssertTrue(try api.input(.mouseMoved(distance: 3), caller: caller("b", remote: true)))
        XCTAssertNotEqual(agent.state, .paused)
        XCTAssertTrue(try api.input(.mouseMoved(distance: 30), caller: caller("b", remote: true)))
        XCTAssertNotEqual(agent.state, .paused, "33 points in all is under the 40 that pause")
        _ = try api.input(.mouseMoved(distance: 30), caller: caller("b", remote: true))
        XCTAssertEqual(agent.state, .paused)
    }

    func testOneEscapeDoesNotPauseTheRun() async throws {
        try await startRemoteRun()
        XCTAssertTrue(try api.input(.escape, caller: caller("b", remote: true)))
        XCTAssertNotEqual(agent.state, .paused)
        XCTAssertTrue(agent.isRunning)
    }

    func testAPointerMoveOfTheUserMakesAHoverLearnTheUserTookTheMouse() async throws {
        try await startRemoteRun()
        let before = phone.names.count
        _ = try api.input(.mouseMoved(distance: 10), caller: caller("b", remote: true))
        XCTAssertEqual(phone.names.count, before, "nothing else was asked of the device")
        let screen = try XCTUnwrap(agent.screen as? DeviceDesktopScreen)
        XCTAssertNotNil(screen, "the run uses the device's screen, which the hover is told about")
    }

    // MARK: S2

    func testEscTwiceStopsTheRunWithItsReason() async throws {
        try await startRemoteRun()
        XCTAssertTrue(try api.input(.escTwice, caller: caller("b", remote: true)))
        try await XCTUnwrap(api.currentRun).value
        XCTAssertEqual(agent.state, .idle)
        XCTAssertEqual(agent.currentTask?.ending, .stopped(by: .voice), "stopped as a local Esc twice stops it")
    }

    // MARK: S4

    func testInputOnTheServersOwnComputerNeitherPausesNorStopsARunOnAnotherComputer() async throws {
        try await startRemoteRun()
        XCTAssertTrue(api.runsOnAnotherComputer)
        api.receiveOnServer(.key(code: 0))
        api.receiveOnServer(.mouseDown)
        api.receiveOnServer(.mouseMoved(distance: 500))
        api.receiveOnServer(.key(code: DesktopInputGuard.escapeCode))
        api.receiveOnServer(.key(code: DesktopInputGuard.escapeCode))
        XCTAssertTrue(agent.state == .thinking || agent.state == .acting, "\(agent.state)")
        XCTAssertTrue(agent.isRunning)
    }

    func testInputOnTheServersOwnComputerStillPausesARunOnIt() async throws {
        try api.start(transcript: "do something", caller: caller("a", remote: false))
        try await waitUntil("the run thinks") { self.agent.state == .thinking || self.agent.state == .acting }
        XCTAssertFalse(api.runsOnAnotherComputer)
        api.receiveOnServer(.key(code: 0))
        XCTAssertEqual(agent.state, .paused)
    }

    // MARK: S5

    func testAnotherDeviceGetsA409AndNothingChanges() async throws {
        try await startRemoteRun()
        XCTAssertThrowsError(try api.input(.key, caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertThrowsError(try api.input(.escTwice, caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertNotEqual(agent.state, .paused)
        XCTAssertTrue(agent.isRunning)
    }

    func testNoRunMeansNothingHappens() throws {
        XCTAssertFalse(try api.input(.key, caller: caller("b", remote: true)))
        XCTAssertFalse(try api.input(.escTwice, caller: caller("b", remote: true)))
        XCTAssertEqual(agent.state, .idle)
    }

    func testTheServersOwnComputersAppReportsNothingToAct() async throws {
        try api.start(transcript: "do something", caller: caller("a", remote: false))
        try await waitUntil("the run thinks") { self.agent.state == .thinking || self.agent.state == .acting }
        XCTAssertFalse(try api.input(.key, caller: caller("a", remote: false)), "the server's own monitor watches its computer")
        XCTAssertNotEqual(agent.state, .paused)
    }

    func testTheEventOfARequestIsChecked() {
        XCTAssertEqual(try DesktopAgentAPI.RemoteInput(event: "mouse_moved", distance: 12), .mouseMoved(distance: 12))
        XCTAssertEqual(try DesktopAgentAPI.RemoteInput(event: "mouse_moved", distance: nil), .mouseMoved(distance: 0))
        XCTAssertEqual(try DesktopAgentAPI.RemoteInput(event: "esc_twice", distance: nil), .escTwice)
        for bad in [(nil, nil), ("typed", nil), ("key_code", 12), ("mouse_moved", -1), ("mouse_moved", Double.nan)] as [(String?, Double?)] {
            XCTAssertThrowsError(try DesktopAgentAPI.RemoteInput(event: bad.0, distance: bad.1)) { XCTAssertEqual(($0 as? APIError)?.code, .invalid) }
        }
    }

    func testMarksThatStayAfterTheRunKeepTheDeviceAsOwnerSoItsScrollClearsThem() async throws {
        try await startRemoteRun()
        runner.drawing([DesktopDrawShape(kind: .box, rect: DesktopRect(x: 1, y: 1, width: 5, height: 5))], message: "Here", window: nil, app: "Notes")
        XCTAssertTrue(runner.inkShowing)
        runner.stop(reason: "the run ended")
        try await XCTUnwrap(api.currentRun).value
        XCTAssertEqual(agent.state, .idle)
        XCTAssertEqual(api.owner, "b", "marks show, so the run still belongs to the device")
        XCTAssertThrowsError(try api.input(.scroll, caller: caller("c", remote: true))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        XCTAssertTrue(runner.inkShowing, "another device cannot clear them")
        XCTAssertTrue(try api.input(.scroll, caller: caller("b", remote: true)))
        XCTAssertFalse(runner.inkShowing, "the scroll cleared the marks")
        XCTAssertNil(api.owner, "and the device let go")
    }
}
