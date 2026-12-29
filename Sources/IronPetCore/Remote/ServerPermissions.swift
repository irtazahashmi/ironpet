import Foundation

/// A folder permission of the server process. macOS keeps these apart from the permissions of the Mac app, so a server that runs as its
/// own program asks for its own.
package enum ServerPermission: String, CaseIterable, Sendable {
    case fullDiskAccess = "full_disk_access"
    case desktop, documents, downloads

    package var title: String {
        switch self {
        case .fullDiskAccess: return "Full Disk Access"
        case .desktop: return "Desktop folder"
        case .documents: return "Documents folder"
        case .downloads: return "Downloads folder"
        }
    }

    package var purpose: String {
        switch self {
        case .fullDiskAccess: return "Lets agents and automations that run on the server read any folder without asking again."
        case .desktop: return "Lets agents and automations that run on the server read files in Desktop."
        case .documents: return "Lets agents and automations that run on the server read files in Documents."
        case .downloads: return "Lets agents and automations that run on the server read files in Downloads."
        }
    }
}

package enum ServerPermissionState: String, Sendable {
    case granted
    case denied
    /// macOS has not asked yet, so the first use shows its prompt.
    case notAsked = "not_asked"
    /// The probe cannot tell.
    case unknown
}

/// Reads the state of the server's own folder permissions. An implementation must not cause a prompt: it reads the state and never
/// touches a protected folder to find out. It answers nil for a permission that does not exist on this system.
package protocol ServerPermissionProbe: Sendable {
    func state(of permission: ServerPermission) -> ServerPermissionState?
}

/// The probe of a host with no such permissions (Linux, Windows). The list is empty.
package struct UnsupportedServerPermissionProbe: ServerPermissionProbe {
    package init() {}
    package func state(of permission: ServerPermission) -> ServerPermissionState? { nil }
}

package enum ServerPermissions {
    /// `{permissions: [{id, name, state, detail}]}`, in the order of `ServerPermission.allCases`, without the ones the probe does not know.
    package static func list(probe: any ServerPermissionProbe) -> [String: Any] {
        ["permissions": ServerPermission.allCases.compactMap { permission -> [String: Any]? in
            guard let state = probe.state(of: permission) else { return nil }
            return ["id": permission.rawValue, "name": permission.title, "state": state.rawValue, "detail": permission.purpose]
        }]
    }
}
