import XCTest
@testable import IronPetCore

@MainActor
final class FakePowerSource: PowerSource {
    var onBattery = false
    var lowPowerMode = false
    var thermal: ThermalLevel = .nominal
    var onChange: (@MainActor () -> Void)?

    func set(battery: Bool = false, lowPower: Bool = false, thermal: ThermalLevel = .nominal) {
        onBattery = battery
        lowPowerMode = lowPower
        self.thermal = thermal
        onChange?()
    }
}

/// A clock the test advances by hand. `schedule` keeps one pending fire per call.
@MainActor
final class FakeJobClock: JobClock {
    struct Pending { let id: Int; let due: TimeInterval; let fire: @MainActor () -> Void }
    private(set) var now: TimeInterval = 0
    private(set) var pending: [Pending] = []
    private var next = 0
    private(set) var delays: [TimeInterval] = []

    func schedule(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void {
        next += 1
        let id = next
        delays.append(delay)
        pending.append(Pending(id: id, due: now + delay, fire: fire))
        return { [weak self] in self?.pending.removeAll { $0.id == id } }
    }

    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let first = pending.filter({ $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = first.due
            pending.removeAll { $0.id == first.id }
            first.fire()
        }
        now = target
    }
}

@MainActor
final class PowerStateTests: XCTestCase {
    func testMultiplierFollowsTheSource() async {
        let source = FakePowerSource()
        let state = PowerState(source: source)
        XCTAssertEqual(state.multiplier, 1)
        source.set(battery: true)
        XCTAssertEqual(state.multiplier, 2)
        source.set(battery: true, lowPower: true)
        XCTAssertEqual(state.multiplier, 4)
        source.set(thermal: .serious)
        XCTAssertEqual(state.multiplier, 4)
        source.set(battery: true, thermal: .critical)
        XCTAssertEqual(state.multiplier, 4)
        source.set(thermal: .fair)
        XCTAssertEqual(state.multiplier, 1)
    }

    func testChangeSignalSendsAfterTheSourceChanged() async {
        let source = FakePowerSource()
        let state = PowerState(source: source)
        var seen: [Double] = []
        let token = state.changes.observe { seen.append(state.multiplier) }
        source.set(battery: true)
        source.set(lowPower: true)
        XCTAssertEqual(seen, [2, 4])
        token.cancel()
    }

    func testReplacingTheSourceAnnouncesTheChange() async {
        let state = PowerState(source: FakePowerSource())
        var count = 0
        let token = state.changes.observe { count += 1 }
        let battery = FakePowerSource()
        battery.onBattery = true
        state.use(battery)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(state.multiplier, 2)
        token.cancel()
    }
}

@MainActor
final class RepeatingJobTests: XCTestCase {
    func testIntervalFollowsPowerWithoutARestart() async {
        let source = FakePowerSource()
        let state = PowerState(source: source)
        let clock = FakeJobClock()
        var fires = 0
        let job = RepeatingJob(every: 10, power: state, clock: clock) { fires += 1 }
        job.start()
        clock.advance(10)
        XCTAssertEqual(fires, 1)
        source.set(battery: true)
        XCTAssertEqual(job.interval, 20)
        clock.advance(19)
        XCTAssertEqual(fires, 1)
        clock.advance(1)
        XCTAssertEqual(fires, 2)
        source.set(battery: true, lowPower: true)
        clock.advance(39)
        XCTAssertEqual(fires, 2)
        clock.advance(1)
        XCTAssertEqual(fires, 3)
        source.set()
        XCTAssertEqual(job.interval, 10)
        clock.advance(10)
        XCTAssertEqual(fires, 4)
        XCTAssertEqual(Array(clock.delays.suffix(2)), [10, 10])
    }

    func testAJobThatDoesNotStretchKeepsItsBase() async {
        let source = FakePowerSource()
        source.onBattery = true
        let clock = FakeJobClock()
        var fires = 0
        let job = RepeatingJob(every: 2, stretches: false, power: PowerState(source: source), clock: clock) { fires += 1 }
        job.start()
        source.set(battery: true, lowPower: true)
        clock.advance(6)
        XCTAssertEqual(fires, 3)
        XCTAssertEqual(job.interval, 2)
    }

    func testStopCancelsAndTheActionCanStopItself() async {
        let state = PowerState(source: FakePowerSource())
        let clock = FakeJobClock()
        var fires = 0
        var job: RepeatingJob!
        job = RepeatingJob(every: 1, power: state, clock: clock) { fires += 1; if fires == 2 { job.stop() } }
        job.start()
        clock.advance(10)
        XCTAssertEqual(fires, 2)
        XCTAssertFalse(job.isRunning)
        XCTAssertTrue(clock.pending.isEmpty)
    }

    func testStoreFilePollsUseTheMultiplier() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("power-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = FakePowerSource()
        let state = PowerState(source: source)
        let clock = FakeJobClock()
        let automations = AutomationStore(
            paths: AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations")),
            watch: true, power: state, clock: clock)
        let dashboards = DashboardStore(paths: DashboardPaths(root: dir.appendingPathComponent("dashboards")), watch: true, power: state, clock: clock)
        XCTAssertEqual(automations.pollInterval, 2)
        XCTAssertEqual(dashboards.pollInterval, 2)
        source.set(battery: true)
        XCTAssertEqual(automations.pollInterval, 4)
        XCTAssertEqual(dashboards.pollInterval, 4)
        source.set(lowPower: true)
        XCTAssertEqual(automations.pollInterval, 8)
        XCTAssertEqual(dashboards.pollInterval, 8)
        XCTAssertNil(AutomationStore(paths: AutomationPaths(file: dir.appendingPathComponent("b.json"), directory: dir), watch: false).pollInterval)
    }
}

@MainActor
final class BackgroundJobSpecTests: XCTestCase {
    private func interval(_ spec: JobSpec, battery: Bool, lowPower: Bool) -> TimeInterval {
        let source = FakePowerSource()
        source.onBattery = battery
        source.lowPowerMode = lowPower
        return RepeatingJob(spec, power: PowerState(source: source), clock: FakeJobClock()) {}.interval
    }

    func testEveryStretchedJobAsksForBaseTimesTheMultiplier() async {
        for spec in BackgroundJobs.all where spec.stretches {
            XCTAssertEqual(interval(spec, battery: false, lowPower: false), spec.base, spec.name)
            XCTAssertEqual(interval(spec, battery: true, lowPower: false), spec.base * 2, spec.name)
            XCTAssertEqual(interval(spec, battery: true, lowPower: true), spec.base * 4, spec.name)
        }
    }

    func testTheJobsTheUserWaitsOnKeepTheirBase() async {
        let waited = BackgroundJobs.all.filter { !$0.stretches }
        XCTAssertEqual(waited, [BackgroundJobs.callActiveRead])
        for spec in waited {
            XCTAssertEqual(interval(spec, battery: true, lowPower: true), spec.base, spec.name)
        }
    }

    func testBaseIntervalsAreTheOnesTheOwnersUsedBefore() async {
        let bases = Dictionary(uniqueKeysWithValues: BackgroundJobs.all.map { ($0.name, $0.base) })
        XCTAssertEqual(bases["config-poll"], 2)
        XCTAssertEqual(bases["welcome-back"], 2)
        XCTAssertEqual(bases["bubble-sweep"], 1)
        XCTAssertEqual(bases["room-suggestions"], 30)
        XCTAssertEqual(bases["update-quiet-moment"], 30)
        XCTAssertEqual(bases["meeting-processing"], 60)
        XCTAssertEqual(bases["journal"], 60)
        XCTAssertEqual(bases["call-safety-read"], 30)
        XCTAssertEqual(bases["call-poll-read"], 2)
        XCTAssertEqual(bases["call-active-read"], 2)
        XCTAssertEqual(Set(bases.keys).count, BackgroundJobs.all.count, "job names are unique")
    }

    func testConfigStorePollFollowsThePowerState() async {
        let source = FakePowerSource()
        let store = ConfigStore(memory: Config(), polling: PowerState(source: source), clock: FakeJobClock())
        XCTAssertEqual(store.pollInterval, 2)
        source.set(battery: true)
        XCTAssertEqual(store.pollInterval, 4)
        source.set(battery: true, lowPower: true)
        XCTAssertEqual(store.pollInterval, 8)
        XCTAssertNil(ConfigStore(memory: Config()).pollInterval)
    }
}
