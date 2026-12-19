import Foundation

/// Notices a microphone that is open but delivers no sound. An engine that lost its input after a route change keeps `running`,
/// so nothing else sees it: the ring freezes and the helper is deaf. One restart is tried, a second silence is a failure.
package struct DesktopMicWatchdog: Equatable {
    package enum Verdict: Equatable { case ok, restart, fail }

    /// How long without a buffer counts as silence. Buffers arrive about every 0.1 s.
    package static let silence: TimeInterval = 2.1

    private var restarted = false
    private var checkedFrom: Date?

    package init() {}

    /// `lastSample` is when the last buffer arrived, nil when none has since the microphone opened. `openedAt` is when it opened.
    package mutating func check(open: Bool, openedAt: Date?, lastSample: Date?, at now: Date) -> Verdict {
        guard open else {
            restarted = false
            checkedFrom = nil
            return .ok
        }
        if let lastSample, let checkedFrom, lastSample > checkedFrom {
            // Sound came back after the restart.
            restarted = false
            self.checkedFrom = nil
        }
        let reference = max(lastSample ?? .distantPast, openedAt ?? .distantPast, checkedFrom ?? .distantPast)
        guard now.timeIntervalSince(reference) >= Self.silence else { return .ok }
        if restarted { return .fail }
        restarted = true
        checkedFrom = now
        return .restart
    }
}

/// The helper's flame must show while desktop mode is on. When it does not and nothing explains it, the controller logs it and shows it again.
package enum DesktopHelperInvariant {
    package static func missing(modeOn: Bool, dismissed: Bool, avatarVisible: Bool, leaving: Bool) -> Bool {
        modeOn && !dismissed && !avatarVisible && !leaving
    }
}
