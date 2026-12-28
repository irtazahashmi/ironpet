import AppKit
import IronPetCore

extension SourceJumper {
    @MainActor static func jump(to session: AgentSession) {
        open(Editors.target(for: session), folder: session.origin.workspace, itermSession: session.origin.itermSessionID,
             session: session, effects: .live)
    }
}

extension SourceJumper.Effects {
    static let live = SourceJumper.Effects(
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
