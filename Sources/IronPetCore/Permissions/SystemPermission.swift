import Foundation

/// A macOS permission ironpet uses, with what it is for and where the user changes it.
package enum SystemPermission: String, CaseIterable, Sendable {
    case accessibility, screenRecording, microphone, inputMonitoring, notifications, calendars, reminders, automationITerm

    /// The bundle id of the terminal the Automation row is about.
    package static let iTermBundleID = "com.googlecode.iterm2"

    package var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring"
        case .notifications: "Notifications"
        case .calendars: "Calendars"
        case .reminders: "Reminders"
        case .automationITerm: "Automation (iTerm2)"
        }
    }

    /// One line on what ironpet uses the permission for.
    package var purpose: String {
        switch self {
        case .accessibility: "Reads text from other apps' windows, controls apps for the desktop agent, and types dictated text."
        case .screenRecording: "Reads windows that have no text, takes pictures for chat and the desktop agent, and records meeting audio from other apps."
        case .microphone: "Voice notes, dictation, meetings and the desktop agent's voice."
        case .inputMonitoring: "Sees the Fn key, for hold-to-talk."
        case .notifications: "Shows system notifications when the pet has something for you."
        case .calendars: "Finds meetings in the room you are in, to suggest recording them, and lets agents read and add events once you connect Calendar."
        case .reminders: "Lets agents read, add and finish reminders once you connect Reminders."
        case .automationITerm: "Jumps to the right iTerm2 tab and reads which folder a session runs in."
        }
    }

    /// True where macOS only says granted or not, so the first Allow press asks and later ones open the pane.
    package var hasNoDeniedSignal: Bool {
        switch self {
        case .accessibility, .screenRecording, .inputMonitoring: true
        default: false
        }
    }

    private var privacyAnchor: String? {
        switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .calendars: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .automationITerm: "Privacy_Automation"
        case .notifications: nil
        }
    }

    /// The System Settings pane for this permission. Notifications open ironpet's own page when its bundle id is known.
    package func paneURL(bundleID: String?) -> URL {
        if let anchor = privacyAnchor {
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
        }
        var link = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let bundleID, !bundleID.isEmpty { link += "?id=\(bundleID)" }
        return URL(string: link)!
    }
}

/// What macOS says about one permission.
package enum PermissionStatus: String, CaseIterable, Equatable, Sendable {
    case granted, denied, notDetermined
    /// An administrator or a profile forbids it.
    case restricted
    /// Cannot be checked now, such as Automation while iTerm2 is not running.
    case unavailable
}

package enum PermissionAction: Equatable, Sendable {
    /// Ask macOS, which shows its prompt.
    case ask
    /// Open the permission's System Settings pane.
    case openPane
    /// Nothing to do: it is allowed, blocked by an administrator or cannot be checked.
    case none
}

extension SystemPermission {
    /// What the Allow button does. `askedThisRun` is true after this app run already called the request function for a
    /// permission macOS reports only as granted or not.
    package func allowAction(status: PermissionStatus, askedThisRun: Bool) -> PermissionAction {
        switch status {
        case .granted, .restricted, .unavailable: .none
        case .notDetermined: .ask
        case .denied: hasNoDeniedSignal && !askedThisRun ? .ask : .openPane
        }
    }
}

/// One line of the Permissions page.
package struct PermissionRow: Equatable, Identifiable, Sendable {
    package let permission: SystemPermission
    package let status: PermissionStatus
    package var id: SystemPermission { permission }
    package var title: String { permission.title }
    package var purpose: String { permission.purpose }

    package init(permission: SystemPermission, status: PermissionStatus) {
        self.permission = permission
        self.status = status
    }

    package var statusText: String {
        switch status {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        case .restricted: "Blocked by your administrator"
        case .unavailable: permission == .automationITerm ? "Checked when iTerm2 is open" : "Unknown"
        }
    }

    /// Whether the row has an Allow button.
    package var showsAllow: Bool {
        switch status {
        case .denied, .notDetermined: true
        case .granted, .restricted, .unavailable: false
        }
    }
}
