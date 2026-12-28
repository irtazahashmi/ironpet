import Foundation
import IronPetCore

/// The server's own folder permissions on macOS, read without a prompt. macOS has no call that reports a Desktop, Documents or Downloads
/// grant without touching the folder, and touching it shows the prompt. So this reads Full Disk Access, which never prompts, and reports
/// the three folders as granted when it is on and as unknown when it is not.
struct HostServerPermissionProbe: ServerPermissionProbe {
    /// Opens a file only Full Disk Access can open. `open(2)` on it never shows a prompt.
    var fullDiskAccess: @Sendable () -> ServerPermissionState = {
        #if os(macOS)
        let path = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let descriptor = open(path, O_RDONLY)
        if descriptor >= 0 {
            close(descriptor)
            return .granted
        }
        return errno == EPERM || errno == EACCES ? .denied : .unknown
        #else
        return .unknown
        #endif
    }

    func state(of permission: ServerPermission) -> ServerPermissionState? {
        let disk = fullDiskAccess()
        switch permission {
        case .fullDiskAccess: return disk
        case .desktop, .documents, .downloads: return disk == .granted ? .granted : .unknown
        }
    }

    /// The probe for this host: the real one on macOS, and the empty one where the permissions do not exist.
    static func make() -> any ServerPermissionProbe {
        #if os(macOS)
        return HostServerPermissionProbe()
        #else
        return UnsupportedServerPermissionProbe()
        #endif
    }
}
