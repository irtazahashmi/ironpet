import Foundation
import IronPetCore
#if os(macOS)
import AppKit
import Darwin
#endif

/// What only a computer with windows can do for a coding-agent session: say which app owns it and bring that app to the front.
/// macOS runs the Mac app's code (`SourceJumper`: AppleScript for iTerm2, URL schemes and commands for the others). Linux and Windows
/// have no such code, so a focus call there answers that the host cannot open the window.
enum HostWindows {
    #if os(macOS)
    static var appInfo: AppInfo? { HostMacAppInfo() }

    /// Brings the session's window to the front, then marks a finished session as seen, as the Mac app's pet does.
    static func focusHandler(api: IronPetAPI, effects: SourceJumper.Effects = .hostLive) -> ((AgentSession) -> Void)? {
        { [weak api] session in
            // `AgentsAPI.focus` calls this on the main actor.
            MainActor.assumeIsolated {
                guard let api else { return }
                focus(session, config: api.settings.config, effects: effects)
                try? api.agents.acknowledge(session.id)
            }
        }
    }

    /// Whether an app of this bundle id is installed on this Mac.
    static var isAppInstalled: ((String) -> Bool)? { { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil } }

    /// The target the config picks for the session, opened with `effects`.
    static func focus(_ session: AgentSession, config: Config, effects: SourceJumper.Effects,
                      isInstalled: (String) -> Bool = { isAppInstalled?($0) ?? false }) {
        // A background job's row opens its thread in a window, which only the app's own windows can show.
        guard session.source != .job else { return }
        let target = Editors.resolve(session: session, openIn: config.openIn, custom: config.editors, isInstalled: isInstalled,
                                     appName: { _ in nil })
        SourceJumper.open(target, folder: session.origin.workspace, itermSession: session.origin.itermSessionID, session: session, effects: effects)
    }
    #else
    static var appInfo: AppInfo? { nil }
    static func focusHandler(api: IronPetAPI) -> ((AgentSession) -> Void)? { nil }
    static var isAppInstalled: ((String) -> Bool)? { nil }
    #endif
}

#if os(macOS)
extension SourceJumper.Effects {
    /// The Mac calls, as the Mac app makes them.
    static let hostLive = SourceJumper.Effects(
        openURL: { url in
            guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else { return false }
            NSWorkspace.shared.open(url)
            return true
        },
        run: SourceJumper.runProcess,
        activate: { bundleID, folder in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if let folder {
                NSWorkspace.shared.open([URL(fileURLWithPath: folder)], withApplicationAt: app, configuration: config)
            } else {
                NSWorkspace.shared.openApplication(at: app, configuration: config)
            }
        },
        findExecutable: { name, bundleID in
            var appFolders: [String] = []
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                appFolders = ["Contents/MacOS", "Contents/Resources", "Contents/Resources/bin"].map { app.appendingPathComponent($0).path }
            }
            return SourceJumper.findExecutable(name, appFolders: appFolders)
        },
        worktreeRoot: SourceJumper.worktreeRoot,
        focusITerm: { raw in
            var error: NSDictionary?
            let result = NSAppleScript(source: SourceJumper.itermScript(raw))?.executeAndReturnError(&error)
            if let error { NSLog("ironpet: iTerm jump failed \(error)") }
            return result?.booleanValue == true
        },
        raiseITerm: {
            NSRunningApplication.runningApplications(withBundleIdentifier: Editors.itermID).first?.activate(options: [.activateAllWindows])
        },
        revealFolder: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) })
}

/// Finds the app that started an agent by walking its parent processes, as the Mac app's `MacAppInfo` does.
struct HostMacAppInfo: AppInfo {
    func owningBundleID(pid: Int32) throws -> String? {
        var current = pid
        var seen = Set<Int32>()
        while current > 1, seen.insert(current).inserted {
            if let path = Self.executablePath(current), let range = path.range(of: ".app/"),
               let id = Bundle(path: String(path[..<range.lowerBound]) + ".app")?.bundleIdentifier { return id }
            guard let next = Self.parent(current) else { return nil }
            current = next
        }
        return nil
    }

    func displayName(bundleID: String) throws -> String? { nil }

    private static func parent(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let ppid = info.kp_eproc.e_ppid
        return ppid > 0 ? ppid : nil
    }

    private static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
#endif
