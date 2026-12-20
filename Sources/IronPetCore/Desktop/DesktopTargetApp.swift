import Foundation

/// Picks the app a desktop request works on. Normally that is the app in front. When an ironpet window (chat, Settings) is in
/// front, it is the last other app that was in front, as long as it still runs.
package final class DesktopTargetApp: @unchecked Sendable { // safe: `previous` is only read and written under `lock`
    private let lock = NSLock()
    private var previous: CaptureApp?

    package init() {}

    /// Call for every app that comes to the front. An ironpet window, an app without a bundle id and the login window are ignored.
    package func activated(_ app: CaptureApp?, isOwn: Bool) {
        guard let app, !isOwn, !app.bundleId.isEmpty, app.bundleId != CaptureFloor.loginWindow else { return }
        lock.lock(); previous = app; lock.unlock()
    }

    /// The app to work on. `front` is the app in front now (nil when ironpet is in front), and `isRunning` tells whether the
    /// remembered app still runs.
    package func target(front: CaptureApp?, isRunning: (CaptureApp) -> Bool) -> CaptureApp? {
        // The login window shows after a lock and never holds a window to control.
        if let front, front.bundleId != CaptureFloor.loginWindow { activated(front, isOwn: false); return front }
        lock.lock(); let remembered = previous; lock.unlock()
        guard let remembered, isRunning(remembered) else { return nil }
        return remembered
    }

    /// The app that owns the topmost normal window, for when an ironpet window is in front and no other app is remembered (right after
    /// a launch). `windows` run from the front to the back. Skipped: ironpet itself, an app with no bundle id, the Dock, the login window,
    /// small overlays, and any app `allowed` refuses (an excluded app, a password manager).
    package static func topmost(of windows: [DesktopWindowRef], ownPid: Int32 = ProcessInfo.processInfo.processIdentifier,
                                allowed: (CaptureApp) -> Bool) -> CaptureApp? {
        windows.first { window in
            let app = window.app
            return app.pid != ownPid && !app.bundleId.isEmpty && app.bundleId != CaptureFloor.dock && app.bundleId != CaptureFloor.loginWindow
                && window.frame.width >= 50 && window.frame.height >= 50 && allowed(app)
        }?.app
    }

    package static let nothingToControl = "No app to control. Click the window you want to control, then try again."
}
