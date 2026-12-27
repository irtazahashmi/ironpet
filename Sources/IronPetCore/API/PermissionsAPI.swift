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

    /// Reads only these statuses again, for a Settings page that lists a few permissions. Skips the ones that do not apply here.
    package func refresh(_ permissions: [SystemPermission]) async -> [PermissionRow] {
        var rows: [PermissionRow] = []
        for permission in permissions where probe.isApplicable(permission) {
            rows.append(PermissionRow(permission: permission, status: await probe.status(permission)))
        }
        return rows
    }

    /// Opens the permission's pane in System Settings, for a permission macOS refused.
    package func openPane(_ permission: SystemPermission) {
        try? opener.open(permission.paneURL(bundleID: bundleID))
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

/// A Settings page that shows permission status lines.
package enum PermissionPage: String, CaseIterable, Sendable {
    case general, voice, meetings, screen, desktopControl, desktopAgent
}

extension PermissionsAPI {
    /// The permissions a page lists for this config. `systemNotifications` is the "also show macOS notifications" switch, which
    /// the announcer keeps outside `Config`. `alsoShow` adds permissions the page keeps in view, such as Calendars right after the
    /// user turned room suggestions on and macOS refused.
    package static func permissions(for page: PermissionPage, config: Config, systemNotifications: Bool = false,
                                    alsoShow: Set<SystemPermission> = []) -> [SystemPermission] {
        var list: [SystemPermission]
        switch page {
        case .voice:
            list = [.microphone, .accessibility]
            if config.hotkeys.dictation.lowercased() == fnShortcut { list.append(.inputMonitoring) }
        case .meetings:
            list = [.microphone, .screenRecording, .accessibility]
            if config.meetings.suggestRoomRecordings { list.append(.calendars) }
        case .screen:
            list = [.accessibility]
            if config.screenCapture.ocr { list.append(.screenRecording) }
        case .desktopControl:
            list = config.desktopControl.enabled ? [.accessibility] : []
        case .desktopAgent:
            list = config.desktopControl.enabled ? [.accessibility, .microphone, .screenRecording] : []
        case .general:
            list = systemNotifications ? [.notifications] : []
        }
        for permission in SystemPermission.allCases where alsoShow.contains(permission) && !list.contains(permission) {
            list.append(permission)
        }
        return list
    }

    /// The status lines a page shows: its permissions that are not granted. A status that cannot be checked shows nothing.
    package static func lines(for page: PermissionPage, config: Config, rows: [PermissionRow], systemNotifications: Bool = false,
                              alsoShow: Set<SystemPermission> = []) -> [PermissionRow] {
        let wanted = permissions(for: page, config: config, systemNotifications: systemNotifications, alsoShow: alsoShow)
        return wanted.compactMap { permission in
            rows.first { $0.permission == permission && $0.isNotGranted }
        }
    }

    /// The config value of the dictation shortcut that holds the Fn key, which needs Input Monitoring.
    private static let fnShortcut = "fn"
}

extension PermissionRow {
    /// True while the user still has something to do: denied, not asked yet or blocked.
    package var isNotGranted: Bool {
        switch status {
        case .denied, .notDetermined, .restricted: true
        case .granted, .unavailable: false
        }
    }

    /// The text of a page's status line, such as "Microphone: not allowed".
    package var lineText: String { "\(title): \(statusText.lowercased())" }
}
