import Foundation

/// The permissions page: every permission that applies here with its status, and the Allow button.
@MainActor
package final class PermissionsAPI {
    private let probe: PermissionProbe
    private let opener: URLOpener
    private let bundleID: String?
    private var askedThisRun: Set<SystemPermission> = []

    package init(probe: PermissionProbe, opener: URLOpener, appInfo: AppInfo) {
        self.probe = probe
        self.opener = opener
        bundleID = (try? appInfo.owningBundleID(pid: ProcessInfo.processInfo.processIdentifier)) ?? nil
    }

    /// Reads every status again. Call it when the page appears and when the app becomes active.
    package func refresh() async -> [PermissionRow] {
        var rows: [PermissionRow] = []
        for permission in SystemPermission.allCases where probe.isApplicable(permission) {
            rows.append(PermissionRow(permission: permission, status: await probe.status(permission)))
        }
        return rows
    }

    /// Runs the Allow button: asks macOS or opens the pane, then reads every status again.
    package func allow(_ permission: SystemPermission) async -> [PermissionRow] {
        let action = permission.allowAction(status: await probe.status(permission), askedThisRun: askedThisRun.contains(permission))
        switch action {
        case .ask:
            askedThisRun.insert(permission)
            await probe.request(permission)
        case .openPane:
            try? opener.open(permission.paneURL(bundleID: bundleID))
        case .none:
            break
        }
        return await refresh()
    }
}
