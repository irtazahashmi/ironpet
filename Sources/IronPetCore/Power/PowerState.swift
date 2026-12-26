import Foundation

/// How hot the machine runs, as `ProcessInfo.ThermalState` reports it.
package enum ThermalLevel: Int, Sendable, Comparable {
    case nominal, fair, serious, critical

    package static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }

    #if canImport(Darwin)
    package init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
    #endif
}

/// Where the power facts come from. The Mac adapter reads the battery with IOKit; tests use a fake.
@MainActor
package protocol PowerSource: AnyObject {
    var onBattery: Bool { get }
    var lowPowerMode: Bool { get }
    var thermal: ThermalLevel { get }
    /// Called after any of the three values may have changed.
    var onChange: (@MainActor () -> Void)? { get set }
}

/// Low Power Mode, thermal state and notifications from Foundation on Apple platforms. The battery read is injected, because it
/// needs IOKit. Elsewhere Foundation has none of these, so the source reports AC power, no Low Power Mode and a nominal thermal state.
@MainActor
package final class ProcessInfoPowerSource: PowerSource {
    package var onChange: (@MainActor () -> Void)?
    private let battery: () -> Bool
    private var observers: [NSObjectProtocol] = []

    package init(battery: @escaping () -> Bool = { false }) {
        self.battery = battery
        #if canImport(Darwin)
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        #endif
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    package var onBattery: Bool { battery() }

    #if canImport(Darwin)
    package var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    package var thermal: ThermalLevel { ThermalLevel(ProcessInfo.processInfo.thermalState) }
    #else
    package var lowPowerMode: Bool { false }
    package var thermal: ThermalLevel { .nominal }
    #endif

    /// The adapter calls this when the battery state changed.
    package func refresh() { onChange?() }
}

/// The power facts and the one number background polling multiplies its interval by:
/// 1 on AC, 2 on battery, 4 in Low Power Mode or at a serious or critical thermal state.
@MainActor
package final class PowerState {
    package static let shared = PowerState()

    /// Sends after the source changed, unlike the stores' signals, so an observer reads the new multiplier at once.
    package let changes = ChangeSignal()
    package private(set) var source: PowerSource

    package init(source: PowerSource? = nil) {
        self.source = source ?? ProcessInfoPowerSource()
        bind()
    }

    /// Replaces the source (the app installs the Mac one at launch) and tells observers.
    package func use(_ source: PowerSource) {
        self.source = source
        bind()
        changes.send()
    }

    private func bind() {
        source.onChange = { [weak self] in self?.changes.send() }
    }

    package var multiplier: Double {
        if source.lowPowerMode || source.thermal >= .serious { return 4 }
        return source.onBattery ? 2 : 1
    }
}
