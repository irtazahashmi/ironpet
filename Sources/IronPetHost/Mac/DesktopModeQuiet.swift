import Foundation
import IronPetCore
import IronPetKit

/// What would turn desktop mode off on this Mac, read by the server's mode watch: a locked screen, a meeting recording, or the apps that
/// hold the microphone for a call. The Swift app reads the same three in `AppDelegate.desktopQuiet()`.
///
/// The server polls the microphone clients itself, because its call monitor runs only with "offer to record calls" on. The detector
/// ignores the desktop app's own clients (`DesktopOverlayWindows.desktopAppPrefix`), whose bundle id is not the server's own, so the open
/// microphone of desktop mode is never a call.
@MainActor
package final class DesktopModeQuiet {
    private let locked: () -> Bool
    private let meetingRecording: () -> Bool
    private let calls: CallMonitor

    /// `monitor` is for tests, which pass one with a fake query. Without it the monitor reads Core Audio.
    package init(locked: @escaping () -> Bool, meetingRecording: @escaping () -> Bool, ignoredMicApps: @escaping () -> [String],
                 monitor: CallMonitor? = nil) {
        self.locked = locked
        self.meetingRecording = meetingRecording
        let detector = CallDetector(source: { [] }, debounce: 0, ignored: { ignoredMicApps() + [DesktopOverlayWindows.desktopAppPrefix] })
        calls = monitor ?? CallMonitor(detector: detector)
        // A monitor that a test passes in has its own detector, which needs the same ignored list.
        calls.detector.ignored = { ignoredMicApps() + [DesktopOverlayWindows.desktopAppPrefix] }
    }

    /// The reason the mic must be quiet now, or nil. The first poll after the monitor starts is empty, so a call shows 2 s later.
    package func quiet() -> DesktopQuiet? {
        if locked() { return .lockedScreen }
        if meetingRecording() { return .meeting }
        calls.start()
        let apps = calls.detector.activeApps
        return apps.isEmpty ? nil : .call(apps: apps.sorted())
    }

    package func stop() { calls.stop() }
}
