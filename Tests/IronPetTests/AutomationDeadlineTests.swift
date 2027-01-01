import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class AutomationDeadlineTests: AutomationTestCase {
    private func script(_ id: String, minutes: Double = 1, enabled: Bool = true) -> Automation {
        Automation(id: id, name: id.uppercased(), enabled: enabled, trigger: .init(type: "script", minutes: minutes, script: "// \(id)"),
                   action: .init(type: "none"), createdBy: "user")
    }

    private func empty() -> AutomationScript.Output { AutomationScript.Output(state: "{}", actions: [], logs: []) }

    private func stuck() async throws -> AutomationScript.Output {
        try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
        return empty()
    }

    func testAStuckRunDoesNotKeepAnotherAutomationFromStarting() async {
        let rig = makeRig([script("slow"), script("fast")])
        var fast = 0
        rig.engine.runScript = { source, _, _ in
            if source.contains("slow") { return try await self.stuck() }
            fast += 1
            return self.empty()
        }
        rig.engine.tick()
        await until("fast ran") { fast == 1 }
        clock.now = clock.now.addingTimeInterval(60)
        rig.engine.tick()
        await until("fast ran on time again") { fast == 2 }
    }

    func testARunPastItsHardDeadlineIsAbandonedAndShowsAsFailed() async {
        let rig = makeRig([script("slow")])
        rig.engine.scriptHardDeadline = 0.2
        var starts = 0
        rig.engine.runScript = { _, _, _ in starts += 1; return try await self.stuck() }
        rig.engine.tick()
        await until("run recorded as failed") { rig.engine.state.history("slow").last?.outcome == "failed" }
        let text = rig.engine.state.history("slow").last?.output ?? ""
        XCTAssertTrue(text.contains("hard deadline"), text)
        await rig.engine.settle()
        clock.now = clock.now.addingTimeInterval(60)
        rig.engine.tick()
        await until("the automation started again") { starts == 2 }
    }

    func testAnAbandonedRunsLateResultIsDropped() async {
        let rig = makeRig([script("late")])
        rig.engine.scriptHardDeadline = 0.1
        var release: CheckedContinuation<Void, Never>?
        rig.engine.runScript = { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return AutomationScript.Output(state: #"{"late":true}"#, actions: [], logs: [])
        }
        rig.engine.tick()
        await until("run abandoned") { rig.engine.state.history("late").last?.outcome == "failed" }
        release?.resume()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(rig.engine.state.scriptState("late"), "state from the abandoned run is not saved")
    }

    // MARK: Overdue health check

    private final class AlertLog {
        var raised: [Signal] = []
        var resolved: [String] = []
    }

    private func watch(_ rig: Rig) -> AlertLog {
        let log = AlertLog()
        rig.service.alert = { signal, _ in log.raised.append(signal) }
        rig.service.resolveAlert = { log.resolved.append($0) }
        return log
    }

    private func advance(_ rig: Rig, seconds: TimeInterval) {
        for _ in 0..<Int(seconds / 30) {
            clock.now = clock.now.addingTimeInterval(30)
            rig.engine.tick()
        }
    }

    func testAnOverdueAutomationRaisesOneAlertAndResolvesWhenItRunsAgain() async {
        let rig = makeRig([script("ci", minutes: 1)])
        let log = watch(rig)
        var release: CheckedContinuation<Void, Never>?
        rig.engine.runScript = { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return self.empty()
        }
        rig.engine.tick()
        advance(rig, seconds: 120)
        XCTAssertTrue(log.raised.isEmpty, "exactly twice the interval is not overdue yet")
        advance(rig, seconds: 30)
        XCTAssertEqual(log.raised.map(\.id), ["automation-overdue:ci"])
        XCTAssertEqual(log.raised.first?.label, "Automation health")
        advance(rig, seconds: 300)
        XCTAssertEqual(log.raised.count, 1, "not repeated while it stays overdue")
        XCTAssertTrue(log.resolved.isEmpty)
        await until("the run is waiting") { release != nil }
        release?.resume()
        await rig.engine.settle()
        advance(rig, seconds: 30)
        XCTAssertEqual(log.resolved, ["automation-overdue:ci"])
        XCTAssertEqual(log.raised.count, 1)
    }

    func testPausedAndActiveClockAutomationsAreNotWatched() {
        var paused = script("paused", minutes: 1, enabled: false)
        paused.enabled = false
        let rig = makeRig([paused, bubble("reminder", minutes: 1, clock: "active")])
        let log = watch(rig)
        rig.engine.tick()
        advance(rig, seconds: 600)
        XCTAssertTrue(log.raised.isEmpty)
    }

    func testAPausedOverdueAutomationResolvesItsAlert() async {
        let rig = makeRig([script("ci", minutes: 1)])
        let log = watch(rig)
        rig.engine.runScript = { _, _, _ in try await self.stuck() }
        rig.engine.tick()
        advance(rig, seconds: 180)
        XCTAssertEqual(log.raised.count, 1)
        rig.engine.set([script("ci", minutes: 1, enabled: false)])
        advance(rig, seconds: 30)
        XCTAssertEqual(log.resolved, ["automation-overdue:ci"])
    }
}
