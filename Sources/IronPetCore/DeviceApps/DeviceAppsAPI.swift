import Foundation
#if canImport(Combine)
import Combine
#endif

/// What Settings → Connect apps → This Mac shows, worked out from the saved state and what macOS says. A pure model, so the rules are
/// a unit test and not a screenshot.
package struct ThisMacModel: Equatable, Sendable {
    package enum Control: Equatable, Sendable {
        case connect, disconnect
        /// macOS refused access: the button opens the app's pane in System Settings.
        case openSettings
        /// Nothing to press, such as access blocked by an administrator.
        case none
    }

    package struct Row: Equatable, Identifiable, Sendable {
        package var app: DeviceApp
        package var title: String
        /// An SF Symbol name.
        package var symbol: String
        package var status: String
        package var control: Control
        package var connected: Bool
        package var id: String { app.rawValue }
        /// `connections.thisMac.calendar` and `connections.thisMac.reminders`.
        package var identifier: String { "connections.thisMac.\(app.rawValue)" }
        package var buttonTitle: String? {
            switch control {
            case .connect: "Connect"
            case .disconnect: "Disconnect"
            case .openSettings: "Open System Settings"
            case .none: nil
            }
        }
        /// `connections.thisMac.calendar.connect`, `.disconnect` or `.settings`.
        package var buttonIdentifier: String? {
            switch control {
            case .connect: identifier + ".connect"
            case .disconnect: identifier + ".disconnect"
            case .openSettings: identifier + ".settings"
            case .none: nil
            }
        }
    }

    package static let heading = "This Mac"
    package static let footer = "Agents read and add through the Calendar and Reminders apps on this Mac. Adding or finishing asks you first. Disconnect removes the tools, and the macOS permission stays on until you turn it off in System Settings."
    package static let accessOff = "macOS access is off. Turn it on in System Settings."

    package var rows: [Row]

    package init(state: DeviceAppsState, statuses: [DeviceApp: PermissionStatus]) {
        rows = DeviceApp.allCases.map { app in
            let status = statuses[app] ?? .unavailable
            let connected = state[app].connected
            let title = app.title
            let symbol = app == .calendar ? "calendar" : "checklist"
            let working = app == .calendar ? "Agents can read and add events" : "Agents can read, add and finish reminders"
            if connected {
                return Row(app: app, title: title, symbol: symbol, status: status == .granted ? working : Self.accessOff, control: .disconnect, connected: true)
            }
            switch status {
            case .denied:
                return Row(app: app, title: title, symbol: symbol, status: Self.accessOff, control: .openSettings, connected: false)
            case .restricted:
                return Row(app: app, title: title, symbol: symbol, status: "Blocked by your administrator.", control: .none, connected: false)
            case .granted, .notDetermined:
                return Row(app: app, title: title, symbol: symbol, status: "Not connected", control: .connect, connected: false)
            case .unavailable:
                return Row(app: app, title: title, symbol: symbol, status: "Not connected", control: .none, connected: false)
            }
        }
    }
}

/// Connecting the Mac's Calendar and Reminders for agents, from Settings. Only the user connects: no agent tool, no setting and no
/// remote route calls `connect` or `disconnect`. Room suggestions keep their own switch and are never read or changed here.
@MainActor
package final class DeviceAppsAPI: ObservableObject {
    @Published package private(set) var state: DeviceAppsState
    @Published package private(set) var statuses: [DeviceApp: PermissionStatus] = [:]

    private let store: DeviceAppsStore
    private let device: DeviceCalendarStore
    private let permissions: PermissionsAPI

    package init(state: DeviceAppsStore, device: DeviceCalendarStore, permissions: PermissionsAPI) {
        store = state
        self.device = device
        self.permissions = permissions
        self.state = state.load()
    }

    package var model: ThisMacModel { ThisMacModel(state: state, statuses: statuses) }

    /// Reads what macOS says about both apps again. Call it when the page appears and when the app becomes active.
    package func refresh() async {
        state = store.load()
        let rows = await permissions.refresh(DeviceApp.allCases.map(\.permission))
        var next: [DeviceApp: PermissionStatus] = [:]
        for app in DeviceApp.allCases { next[app] = rows.first { $0.permission == app.permission }?.status ?? .unavailable }
        statuses = next
    }

    /// Granted connects. Not asked yet asks macOS once and connects only when the answer is granted. Refused or blocked asks nothing and
    /// stays disconnected. Returns whether the app is connected afterwards.
    @discardableResult
    package func connect(_ app: DeviceApp) async -> Bool {
        await refresh()
        switch statuses[app] ?? .unavailable {
        case .granted:
            store.setConnected(app, true)
        case .notDetermined:
            if await device.requestAccess(for: app) { store.setConnected(app, true) }
        case .denied, .restricted, .unavailable:
            break
        }
        await refresh()
        return state[app].connected
    }

    /// Removes the tools and clears the app's Always allow choices. The macOS permission stays on.
    package func disconnect(_ app: DeviceApp) {
        store.setConnected(app, false)
        state = store.load()
    }

    /// Opens the app's pane in System Settings, for a refused permission.
    package func openSystemSettings(_ app: DeviceApp) {
        permissions.openPane(app.permission)
    }
}
