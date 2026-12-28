import AppKit
import IronPetCore

extension Editors {
    // MARK: Live lookups

    static func isInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static func appName(_ bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let info = Bundle(url: url)?.infoDictionary
        return (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    @MainActor static func target(for session: AgentSession) -> OpenTarget {
        let config = SettingsAPI.live.config
        return resolve(session: session, openIn: config.openIn, custom: config.editors,
                       isInstalled: isInstalled, appName: appName)
    }

    @MainActor static func installed() -> [OpenTarget] {
        available(custom: SettingsAPI.live.config.editors, isInstalled: isInstalled)
    }

    @MainActor static func label(for session: AgentSession) -> String {
        session.source == .job ? "Open the job's thread" : "Open in \(target(for: session).name)"
    }
}
