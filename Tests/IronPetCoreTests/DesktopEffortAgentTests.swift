import XCTest
@testable import IronPetCore

/// A scripted model that says how it can change effort, and records what each request carried.
final class EffortProvider: DesktopModelProvider, @unchecked Sendable {
    var name = "Effort model"
    var effortSupport: DesktopEffortSupport
    var script: [[DesktopToolCall]]
    /// Throws an effort-update refusal when a request's history carries a changed level.
    var refusesEffortUpdates = false
    private(set) var histories: [[DesktopMessage]] = []
    private(set) var tools: [[String]] = []
    private(set) var systems: [String] = []
    private(set) var refusals = 0

    init(_ script: [[DesktopToolCall]], support: DesktopEffortSupport = .perMessage) {
        self.script = script
        effortSupport = support
    }

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools defs: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        histories.append(history)
        tools.append(defs.map(\.name))
        systems.append(system)
        if refusesEffortUpdates, EffortProvider.levels(in: history).contains(where: { $0 != nil }) {
            refusals += 1
            var error = DesktopProviderError("OpenAI HTTP 400: Unknown item type configuration_update")
            error.rejectedEffortUpdate = true
            throw error
        }
        let index = histories.count - 1 - refusals
        var calls = index >= 0 && index < script.count ? script[index] : []
        for number in calls.indices {
            calls[number].id = "turn\(index)-\(number)"
            _ = await run(calls[number])
        }
        return DesktopTurn(text: calls.isEmpty ? "Nothing to do." : "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: 0.02, total: 0.03)
    }

    static func levels(in history: [DesktopMessage]) -> [String?] {
        history.flatMap { message -> [String?] in
            if case .results(let list, _) = message { return list.map(\.effort) }
            return []
        }
    }
}

/// Part BA against the loop: the tool, the reset rules, the raise on a refused done, the log lines and the frame JSON (S609, S612 to S617,
/// S620, S622).
@MainActor
final class DesktopEffortAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: EffortProvider!
    var logged: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func set(_ level: String) -> DesktopToolCall { call("set_effort", ["level": level]) }
    private func finished() -> DesktopToolCall { call("done", ["summary": "Done.", "outcome": "done", "check": "The screen shows it."]) }
    private func partial() -> DesktopToolCall { call("done", ["summary": "Not over.", "outcome": "partial", "check": "Still playing."]) }
    private func end(_ text: String) -> DesktopToolCall { call("update_task", ["mode": "end", "ends_when": text]) }
    private func results(_ history: [DesktopMessage]) -> [DesktopMessage.Result] {
        history.flatMap { message -> [DesktopMessage.Result] in
            if case .results(let list, _) = message { return list }
            return []
        }
    }
    private func changingKeys() {
        var count = 0
        screen.result = { [unowned self] call in
            if call.name == "key" { count += 1; screen.tree = "Frontmost app: Chrome\n[1] button \"Hold\"\nMove \(count)" }
            return DesktopToolResult(text: "ok", how: "fake")
        }
    }
    private func effortLines() -> [String] { logged.filter { $0.hasPrefix("Step ") && $0.contains(": effort ") } }

    // MARK: S609: the change reaches the next request

    func testASetEffortCallRaisesTheLevelOfTheNextRequestAndTheResultSaysSo() async {
        provider = EffortProvider([[set("high")], [call("key", ["combo": "left"])], [finished()]])
        let result = await agent.run(transcript: "play tetris until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        let second = results(provider.histories[1])
        XCTAssertEqual(second.first?.outcome.text, "Effort is now high for the next steps.")
        XCTAssertEqual(second.first?.effort, "high", "the next request carries the change")
        let third = results(provider.histories[2])
        XCTAssertNil(third.last?.effort, "the level is sent once, then it stays in place")
        XCTAssertEqual(DesktopEffort.level(in: provider.histories[2], start: .low), .high)
    }

    func testTheToolAndThePromptLineAreOfferedWhereTheProviderCanChangeEffort() async {
        provider = EffortProvider([[finished()]])
        _ = await agent.run(transcript: "open mail", timing: DesktopTiming())
        XCTAssertTrue(provider.tools[0].contains("set_effort"))
        XCTAssertTrue(provider.systems[0].contains(DesktopAgentPrompt.effortLine))
    }

    // MARK: S617: no per-message form

    func testAProviderWithoutPerMessageEffortGetsNoToolNoPromptLineAndNoEffortLines() async {
        provider = EffortProvider([[end("game over"), call("key", ["combo": "left"])], [partial()], [call("key", ["combo": "left"])], [finished()]], support: .none)
        changingKeys()
        let result = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertFalse(provider.tools[0].contains("set_effort"))
        XCTAssertFalse(provider.systems[0].contains("set_effort"))
        XCTAssertTrue(effortLines().isEmpty, "\(logged)")
        XCTAssertTrue(provider.histories.flatMap { EffortProvider.levels(in: $0) }.allSatisfy { $0 == nil }, "a refused done raises nothing here")
    }

    // MARK: S612, S613, S615

    func testALevelAboveTheMaximumIsClampedWithTheClampedText() async {
        agent.effortSettings = { (.low, .medium) }
        provider = EffortProvider([[set("high")], [finished()]])
        _ = await agent.run(transcript: "open mail", timing: DesktopTiming())
        let first = results(provider.histories[1]).first
        XCTAssertEqual(first?.outcome.text, "Effort is now medium for the next steps (the highest the user allows).")
        XCTAssertEqual(first?.effort, "medium")
        XCTAssertTrue(effortLines().contains("Step 2: effort medium (clamped to max)"), "\(logged)")
    }

    func testTheModelMayGoBelowTheStartLevel() async {
        agent.effortSettings = { (.medium, .high) }
        provider = EffortProvider([[set("low")], [finished()]])
        _ = await agent.run(transcript: "open mail", timing: DesktopTiming())
        XCTAssertEqual(results(provider.histories[1]).first?.effort, "low")
        XCTAssertTrue(effortLines().contains("Step 1: effort medium (picker)"), "\(logged)")
        XCTAssertTrue(effortLines().contains("Step 2: effort low (set by the model)"), "\(logged)")
    }

    func testTwoSetEffortCallsInOneStepSendOnlyTheLast() async {
        provider = EffortProvider([[set("high"), set("medium")], [finished()]])
        _ = await agent.run(transcript: "open mail", timing: DesktopTiming())
        let list = results(provider.histories[1])
        XCTAssertEqual(list.count, 2)
        XCTAssertNil(list.first?.effort)
        XCTAssertEqual(list.last?.effort, "medium")
        XCTAssertEqual(DesktopEffort.level(in: provider.histories[1], start: .low), .medium)
    }

    // MARK: S614: the resets

    func testANewRequestStartsAtTheStartLevelAgain() async {
        agent.effortSettings = { (.medium, .high) }
        provider = EffortProvider([[set("high")], [finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        logged.removeAll()
        provider = EffortProvider([[finished()]])
        _ = await agent.run(transcript: "open mail", timing: DesktopTiming())
        XCTAssertEqual(effortLines(), ["Step 1: effort medium (picker)"])
        XCTAssertTrue(results(provider.histories[0]).isEmpty)
    }

    func testARedirectResetsTheLevelAndTheResetIsSentLikeAChange() async {
        provider = EffortProvider([[set("high")], [call("update_task", ["mode": "add", "task": "and then open mail"])], [finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        let afterRedirect = results(provider.histories[2])
        XCTAssertEqual(afterRedirect.last?.effort, "low", "an add redirect goes back to the start level")
        XCTAssertEqual(DesktopEffort.level(in: provider.histories[2], start: .low), .low)
        provider = EffortProvider([[set("high")], [call("update_task", ["mode": "replace", "task": "open mail instead"])], [finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        XCTAssertEqual(results(provider.histories[2]).last?.effort, "low", "so does a replace")
    }

    // MARK: S616: a refused partial done raises one level

    func testARefusedPartialDoneRaisesOneLevelAtATimeAndSaysWhenItIsAtTheMaximum() async {
        changingKeys()
        provider = EffortProvider([[end("game over"), call("key", ["combo": "left"])], [partial()], [call("key", ["combo": "left"])], [partial()],
                                   [call("key", ["combo": "left"])], [partial()], [call("key", ["combo": "left"])], [finished()]])
        let result = await agent.run(transcript: "play tetris until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        let refusals = results(provider.histories.last ?? []).filter { $0.call.name == "done" && $0.outcome.isError }
        XCTAssertEqual(refusals.map(\.effort), ["medium", "high", nil], "low to medium, then high, then nothing at the maximum")
        XCTAssertTrue(refusals[0].outcome.text.contains("Keep going. Effort is now medium."), refusals[0].outcome.text)
        XCTAssertTrue(effortLines().contains { $0.hasSuffix("effort medium (raised: refused done)") }, "\(logged)")
        XCTAssertTrue(effortLines().contains { $0.hasSuffix("effort high (raised: refused done)") }, "\(logged)")
        XCTAssertTrue(effortLines().contains { $0.hasSuffix("effort high (at max, no raise)") }, "\(logged)")
    }

    func testTheRaiseStopsAtAMaximumOfMedium() async {
        agent.effortSettings = { (.low, .medium) }
        changingKeys()
        provider = EffortProvider([[end("game over"), call("key", ["combo": "left"])], [partial()], [call("key", ["combo": "left"])], [partial()],
                                   [call("key", ["combo": "left"])], [finished()]])
        _ = await agent.run(transcript: "play tetris until game over", timing: DesktopTiming())
        let refusals = results(provider.histories.last ?? []).filter { $0.call.name == "done" && $0.outcome.isError }
        XCTAssertEqual(refusals.map(\.effort), ["medium", nil])
        XCTAssertFalse(effortLines().contains { $0.contains("effort high") }, "\(logged)")
    }

    // MARK: S620: the log and the frame JSON

    func testEveryStepHasALineAndNoLineNamesAModelOrAKey() async {
        provider = EffortProvider([[set("high")], [call("key", ["combo": "left"])], [finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        XCTAssertEqual(effortLines(), ["Step 1: effort low (picker)", "Step 2: effort high (set by the model)", "Step 3: effort high (set by the model)"])
        for line in effortLines() { XCTAssertFalse(line.contains("claude") || line.contains("gpt") || line.contains("sk-"), line) }
    }

    func testTheFrameJSONCarriesTheEffortAndItsSource() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("effort-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nTetris", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800))
        }
        agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50]) })
        provider = EffortProvider([[set("high")], [finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }.sorted()
        XCTAssertEqual(names.count, 2, "\(names)")
        func record(_ name: String) throws -> DesktopFrameRecord {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(DesktopFrameRecord.self, from: Data(contentsOf: folder.appendingPathComponent(name)))
        }
        let first = try record(names[0]), second = try record(names[1])
        XCTAssertEqual(first.effort, "low")
        XCTAssertEqual(first.effortSource, "picker")
        XCTAssertEqual(second.effort, "high")
        XCTAssertEqual(second.effortSource, "model")
    }

    /// Bench round 11: test 17's frames were written over test 16's, because both runs used one task stamp and each restarted its step count.
    func testASecondRunUnderTheSameTaskStampKeepsTheFirstRunsFrames() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stamp-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nTetris", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800))
        }
        agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50]) })
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        agent.now = { instant }
        provider = EffortProvider([[finished()]])
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        provider = EffortProvider([[finished()]])
        _ = await agent.run(transcript: "play tetris again", timing: DesktopTiming())
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(names.count, 2, "one frame for each run, none written over: \(names.sorted())")
    }

    // MARK: S622: a model that refuses the update

    func testARefusedEffortUpdateTurnsTheToolOffForTheTaskAndTheTaskGoesOn() async {
        provider = EffortProvider([[set("high")], [call("key", ["combo": "left"])], [finished()]])
        provider.refusesEffortUpdates = true
        let result = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider.refusals, 1)
        XCTAssertTrue(logged.contains("The model did not accept an effort change, so set_effort is off for this task."), "\(logged)")
        XCTAssertFalse(provider.tools.last?.contains("set_effort") ?? true, "the tool is gone from the next request")
        XCTAssertTrue(provider.histories.last.map { EffortProvider.levels(in: $0).allSatisfy { $0 == nil } } ?? false, "the update is not sent again")
        XCTAssertEqual(logged.filter { $0.hasPrefix("The model did not accept an effort change") }.count, 1, "said once")
    }

    func testTheCodexWordingSaysFromTheNextTurn() async {
        provider = EffortProvider([[set("high")], [finished()]], support: .nextTurn)
        _ = await agent.run(transcript: "play tetris", timing: DesktopTiming())
        XCTAssertEqual(results(provider.histories[1]).first?.outcome.text, "Effort is now high from the next turn.")
    }
}
