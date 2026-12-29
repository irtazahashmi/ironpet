import AppKit
import ApplicationServices
import IronPetCore

/// When each process last came to the front, so "open X" with two processes of X can pick the one used last.
package final class DesktopAppActivity: @unchecked Sendable { // safe: `last` is only read and written under `lock`
    package static let shared = DesktopAppActivity()

    private let lock = NSLock()
    private var last: [Int32: Date] = [:]

    package func noteActivated(_ pid: Int32) {
        lock.lock(); last[pid] = Date(); lock.unlock()
    }

    package func lastActivated(_ pid: Int32) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return last[pid]
    }

    package static func info(for app: NSRunningApplication, front: Int32?) -> DesktopProcessInfo {
        DesktopProcessInfo(pid: app.processIdentifier, regular: app.activationPolicy == .regular, hidden: app.isHidden,
                           frontmost: app.processIdentifier == front, lastActivated: shared.lastActivated(app.processIdentifier))
    }
}

/// The Mac side of opening an app: NSWorkspace for what runs and what is installed, Accessibility for windows, an Apple event for the
/// Dock click.
@MainActor
package final class LiveDesktopAppSystem: DesktopAppSystem {
    package init() {}
    private static let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                                  NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]

    /// The installed apps are read from disk with their bundle ids, which is slower than a directory listing, so the list is kept
    /// for a short time. Names are asked for while the user is still speaking.
    private var installed: (at: Date, list: [DesktopAppCandidate])?
    private static let installedLife: TimeInterval = 30

    package func candidates() -> [DesktopAppCandidate] {
        var list: [DesktopAppCandidate] = []
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for running in NSWorkspace.shared.runningApplications {
            let policy: DesktopAppPolicy = running.activationPolicy == .regular ? .regular : running.activationPolicy == .accessory ? .accessory : .prohibited
            let bundleId = running.bundleIdentifier ?? ""
            guard DesktopAppFilter.accepts(bundleId: bundleId, policy: policy), !CaptureFloor.deniesApp(bundleId),
                  let name = running.localizedName, let url = running.bundleURL else { continue }
            list.append(DesktopAppCandidate(name: name, bundleId: bundleId, path: url.path, menuBar: policy == .accessory,
                                            processes: [DesktopAppActivity.info(for: running, front: front)]))
        }
        return list + installedApps()
    }

    private func installedApps() -> [DesktopAppCandidate] {
        if let installed, Date().timeIntervalSince(installed.at) < Self.installedLife { return installed.list }
        var list: [DesktopAppCandidate] = []
        for folder in Self.folders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items where item.hasSuffix(".app") {
                // The name of a password manager never reaches the model, not even in a list of near matches.
                guard !CaptureFloor.deniesApp(item.lowercased().replacingOccurrences(of: " ", with: "")) else { continue }
                let url = URL(fileURLWithPath: folder).appendingPathComponent(item)
                list.append(DesktopAppCandidate(name: String(item.dropLast(4)), bundleId: Bundle(url: url)?.bundleIdentifier ?? "", path: url.path))
            }
        }
        installed = (Date(), list)
        return list
    }

    private func axApp(_ pid: Int32) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.5)
        return root
    }

    private func windows(of pid: Int32) -> [AXUIElement]? {
        guard let root = axApp(pid) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, "AXWindows" as CFString, &value) == .success else { return nil }
        return value as? [AXUIElement]
    }

    private func isMinimised(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXMinimized" as CFString, &value) == .success else { return false }
        return (value as? Bool) == true
    }

    package func state(of pid: Int32) -> DesktopRunningState {
        let app = NSRunningApplication(processIdentifier: pid)
        let windows = windows(of: pid)
        return DesktopRunningState(hidden: app?.isHidden ?? false, regular: app?.activationPolicy == .regular,
                                   windows: windows?.count, minimised: windows?.filter(isMinimised).count)
    }

    package func unhide(_ pid: Int32) { NSRunningApplication(processIdentifier: pid)?.unhide() }

    package func restoreMinimised(_ pid: Int32) {
        guard let first = windows(of: pid)?.first(where: isMinimised) else { return }
        AXUIElementSetAttributeValue(first, "AXMinimized" as CFString, kCFBooleanFalse)
    }

    package func activate(_ pid: Int32) { NSRunningApplication(processIdentifier: pid)?.activate() }

    package func reopen(_ pid: Int32) {
        let event = NSAppleEventDescriptor.appleEvent(withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                                      targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                                                      returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        _ = try? event.sendEvent(options: [.noReply], timeout: 2)
    }

    package func launch(_ path: String) async -> Int32? {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return (try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration))?.processIdentifier
    }

    package func openRunning(_ pid: Int32) async {
        guard let running = NSRunningApplication(processIdentifier: pid), let url = running.bundleURL else { activate(pid); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        // With several processes of one bundle, the workspace may have picked another one. This one is the one meant.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { running.activate() }
    }

    package func raise(_ pid: Int32) {
        guard let root = axApp(pid) else { return }
        AXUIElementSetAttributeValue(root, "AXFrontmost" as CFString, kCFBooleanTrue)
        if let window = windows(of: pid)?.first(where: { !isMinimised($0) }) { AXUIElementPerformAction(window, "AXRaise" as CFString) }
    }

    package func hiddenReason(_ pid: Int32) -> String? {
        guard let windows = windows(of: pid) else { return nil }
        if windows.isEmpty { return "running with no window on this Space" }
        for window in windows {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success, (value as? Bool) == true { return "in full screen on its own Space" }
        }
        return nil
    }

    package func waitForFront(_ pid: Int32, within seconds: Double) async -> Bool {
        let tries = max(1, Int(seconds / 0.05))
        for _ in 0..<tries {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    package func waitForFront(_ pid: Int32) async -> Bool {
        for _ in 0..<40 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    package func settle() async { try? await Task.sleep(nanoseconds: 300_000_000) }
}

/// Finds an app by name among the running and the installed ones and opens it. The choices live in `DesktopAppOpener`.
@MainActor
package final class LiveDesktopAppLauncher: DesktopAppLauncher {
    package init() {}
    private let opener = DesktopAppOpener(system: LiveDesktopAppSystem())

    package func exists(_ name: String) -> Bool { opener.exists(name) }
    package func nameContinues(_ name: String) -> Bool { opener.nameContinues(name) }

    package func openResult(_ name: String) async -> DesktopAppOpen { await opener.open(name) }

    package func open(_ name: String) async -> String? {
        if case .opened(let opened) = await opener.open(name) { return opened }
        return nil
    }

    package func bringToFront(pid: Int32, name: String) async -> DesktopAppOpen { await opener.bringToFront(pid: pid, name: name) }

    package func openFolder(_ url: URL) async -> Bool { NSWorkspace.shared.open(url) }
}
