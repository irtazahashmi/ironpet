import XCTest
@testable import IronPet
@testable import IronPetCore

/// `system_key` on a synthetic Mac with Chrome in front: S33 to S35. The poll for the new level waits through an injected no-op.
@MainActor
final class DesktopSystemKeyTests: XCTestCase {
    var ax: FakeAX!
    var poster: FakePoster!
    var screen: ServiceDesktopScreen!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []
    var enabled = true
    let chrome = CaptureApp(bundleId: "com.example.browser", name: "Browser", pid: 100)

    override func setUp() async throws {
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Page"), [FakeEl(AXNode(role: "TextField", title: "Address"))]))
        poster = FakePoster()
        ax.keyPoster = poster
        records = []
        questions = []
        enabled = true
    }

    private func start(volume reads: [DesktopOutputVolume?]) {
        ax.volumeReader = FakeVolumeReader(reads)
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { [unowned self] in enabled }
        deps.approve = { _ in XCTFail("the screen's approver replaces this one"); return false }
        deps.record = { [unowned self] in records.append($0) }
        deps.settle = { _ in }
        deps.settleWait = { _ in }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: FakeLauncher())
    }

    private func run(_ name: String, _ args: [String: Any]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            return false
        }
    }

    // S33
    func testVolumeDownFiveTimesPostsOneMediaSequenceAndReportsTheRealLevel() async {
        start(volume: [DesktopOutputVolume(level: 0.62), DesktopOutputVolume(level: 0.31)])
        let result = await run("system_key", ["name": "volume_down", "count": 5])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "Volume is 31% now (was 62%).")
        XCTAssertEqual(poster.sent.count, 1)
        XCTAssertEqual(poster.sent[0].count, 10)
        XCTAssertTrue(poster.sent[0].allSatisfy { $0.kind == .media && $0.keyCode == 1 })
        XCTAssertTrue(ax.posted.isEmpty, "no key went to Chrome or any app")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.action, "system_key volume_down x5")
        XCTAssertEqual(records.first?.outcome, .done)
    }

    func testItWorksWithNoAppInFront() async {
        start(volume: [DesktopOutputVolume(level: 0.62), DesktopOutputVolume(level: 0.31)])
        ax.frontmost = false
        ax.frontPid = -1
        let result = await run("system_key", ["name": "volume_down", "count": 5])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "Volume is 31% now (was 62%).")
    }

    func testWithDesktopControlOffItPostsNothing() async {
        start(volume: [DesktopOutputVolume(level: 0.62)])
        enabled = false
        let result = await run("system_key", ["name": "volume_down"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Desktop control is off"), result.text)
        XCTAssertTrue(poster.sent.isEmpty)
    }

    func testALevelThatStaysIsAnErrorAndAFailedRecord() async {
        start(volume: [DesktopOutputVolume(level: 0.62)])
        let result = await run("system_key", ["name": "volume_down", "count": 1])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("stayed at 62%"), result.text)
        XCTAssertEqual(records.first?.outcome, .failed)
    }

    func testAnActionThatSwitchesTheFrontMarksItPendingAndPostsOnce() async {
        start(volume: [nil])
        let result = await run("system_key", ["name": "spotlight"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasSuffix(DesktopSystemKeys.afterNote), result.text)
        XCTAssertEqual(poster.sent.count, 1)
        XCTAssertEqual(poster.sent[0].map(\.keyCode), [55, 49, 49, 55])
    }

    // S34
    func testNoSystemKeyEverAsksAndCmdQStillDoes() async {
        start(volume: [DesktopOutputVolume(level: 0.5), DesktopOutputVolume(level: 0.6)])
        for name in DesktopSystemKeyAction.names { _ = await run("system_key", ["name": name]) }
        XCTAssertTrue(questions.isEmpty, "\(questions)")
        _ = await run("key", ["combo": "cmd+q"])
        XCTAssertFalse(questions.isEmpty, "cmd+q asks, as today")
        XCTAssertTrue(ax.posted.isEmpty, "declined")
    }

    func testAFreeComboFailsAtParseAndPostsNothing() async {
        start(volume: [nil])
        poster.sent = []
        let result = await run("system_key", ["name": "cmd+q"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("is not a system key"), result.text)
        XCTAssertTrue(poster.sent.isEmpty)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    // S35
    func testTheToolTextsPointToSystemKey() throws {
        let tools = DesktopAgentTools.all
        let system = try XCTUnwrap(tools.first { $0.name == "system_key" })
        XCTAssertEqual((system.properties["name"] as? [String: Any])?["enum"] as? [String], DesktopSystemKeyAction.names)
        XCTAssertEqual((system.properties["count"] as? [String: Any])?["type"] as? String, "integer")
        XCTAssertEqual(system.required, ["name"])
        let key = try XCTUnwrap(tools.first { $0.name == "key" })
        XCTAssertTrue(key.description.contains("It goes to the front app first, as a real keyboard does"), key.description)
        XCTAssertTrue(key.description.contains("Volume, brightness, media keys and Mission Control use system_key"), key.description)
        XCTAssertTrue(key.description.contains("cmd+tab"), "key takes cmd+tab now")
        XCTAssertTrue(DesktopAgentPrompt.system.contains("Volume, brightness, music playback and Mission Control: system_key. Every other key, Cmd+Tab and Cmd+Space included: key."))
        XCTAssertTrue(DesktopAgentPrompt.system.contains("Say the level a volume key reports"))
        let click = try XCTUnwrap(tools.first { $0.name == "click" })
        XCTAssertTrue(click.description.contains("moves the real pointer, clicks, and puts the pointer back"), click.description)
        let mcp = DesktopMCP.tools.first { $0["name"] as? String == "desktop_key" }?["description"] as? String
        XCTAssertTrue(mcp?.contains("never change volume, brightness or media") == true)
        func title(_ name: String) -> String { DesktopStepTitle.title(for: DesktopToolCall(name: "system_key", args: ["name": name])) }
        XCTAssertEqual(title("volume_down"), "Turning the volume down")
        XCTAssertEqual(title("spotlight"), "Opening Spotlight")
        XCTAssertEqual(title("mission_control"), "Opening Mission Control")
    }
}
