import Foundation
import IOKit.ps
import IronPetCore

/// Battery, Low Power Mode and thermal state for `PowerState`. Low Power Mode and thermal state come from `ProcessInfo`;
/// IOKit tells whether the Mac runs on battery and calls back when the power source changes.
@MainActor
final class MacPowerSource: PowerSource {
    var onChange: (@MainActor () -> Void)? {
        get { base.onChange }
        set { base.onChange = newValue }
    }

    private let base: ProcessInfoPowerSource
    private var runLoopSource: CFRunLoopSource?

    init() {
        base = ProcessInfoPowerSource(battery: Self.readOnBattery)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let owner = Unmanaged<MacPowerSource>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { owner.base.refresh() } // the run loop source is on the main run loop
        }, context)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
        runLoopSource = source
    }

    var onBattery: Bool { base.onBattery }
    var lowPowerMode: Bool { base.lowPowerMode }
    var thermal: ThermalLevel { base.thermal }

    /// True when the providing power source is the battery. A Mac without a battery reports AC.
    nonisolated static func readOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        guard let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }
}
