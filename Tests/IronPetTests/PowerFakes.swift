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
