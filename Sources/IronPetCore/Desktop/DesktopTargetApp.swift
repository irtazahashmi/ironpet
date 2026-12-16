import Foundation

/// Picks the app a desktop request works on. Normally that is the app in front. When an ironpet window (chat, Settings) is in
/// front, it is the last other app that was in front, as long as it still runs.
package final class DesktopTargetApp: @unchecked Sendable { // safe: `previous` is only read and written under `lock`
    private let lock = NSLock()
    private var previous: CaptureApp?

    package init() {}

    /// Call for every app that comes to the front. An ironpet window and an app without a bundle id are ignored.
    package func activated(_ app: CaptureApp?, isOwn: Bool) {
        guard let app, !isOwn, !app.bundleId.isEmpty else { return }
        lock.lock(); previous = app; lock.unlock()
    }

    /// The app to work on. `front` is the app in front now (nil when ironpet is in front), and `isRunning` tells whether the
    /// remembered app still runs.
    package func target(front: CaptureApp?, isRunning: (CaptureApp) -> Bool) -> CaptureApp? {
        if let front { activated(front, isOwn: false); return front }
        lock.lock(); let remembered = previous; lock.unlock()
        guard let remembered, isRunning(remembered) else { return nil }
        return remembered
    }

    package static let nothingToControl = "No app to control. Click the window you want to control, then try again."
}
