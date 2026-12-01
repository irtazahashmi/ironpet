import Foundation

/// A macOS permission the screen step walks the user through.
package enum ScreenPermission: String, CaseIterable, Equatable {
    case accessibility, screenRecording

    package var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }

    /// The System Settings page for this permission.
    package var settingsURL: String {
        switch self {
        case .accessibility: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .screenRecording: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        }
    }
}

/// The choices on the screen step. The step writes retention days and excluded apps to `Config.screenCapture` as they change,
/// and the two switches only after every permission they need is granted, so Skip leaves capture off.
package struct ScreenStepChoices: Equatable {
    package var remember = false
    package var readImages = false
    package var retentionDays = 30
    package var excludedApps: [String] = []

    package static let retentionOptions = [7, 14, 30, 90, 365]

    package init(_ config: Config.ScreenCapture = Config.ScreenCapture()) {
        remember = config.enabled
        readImages = config.ocr
        retentionDays = config.retentionDays
        excludedApps = config.excludedApps
    }

    /// Screen Recording is only needed for reading text from images, and only when screen memory is on at all.
    package var permissions: [ScreenPermission] { remember ? (readImages ? [.accessibility, .screenRecording] : [.accessibility]) : [] }

    /// The one line the ready screen shows for this step.
    package var summary: String {
        guard remember else { return "Off" }
        return "On · kept \(retentionDays) days" + (readImages ? " · reads images" : "")
    }

    /// Adds an app once; ignores blanks.
    package mutating func exclude(_ entry: String) {
        let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty, !excludedApps.contains(value) { excludedApps.append(value) }
    }
}

/// Walks the permissions one at a time: the first one not yet granted is the current one, and the rest wait behind it.
package struct ScreenPermissionWalk: Equatable {
    package let permissions: [ScreenPermission]
    package private(set) var granted: Set<ScreenPermission> = []

    package init(_ permissions: [ScreenPermission]) { self.permissions = permissions }

    package var current: ScreenPermission? { permissions.first { !granted.contains($0) } }
    package var isComplete: Bool { current == nil }

    /// Reads the system's answer for every permission. A permission that was granted and later revoked is waiting again.
    package mutating func refresh(isGranted: (ScreenPermission) -> Bool) {
        granted = Set(permissions.filter(isGranted))
    }
}
