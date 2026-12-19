import Foundation

/// Reads and asks for the permissions the OS keeps for this app. The Mac adapter is `MacPermissionProbe`.
package protocol PermissionProbe: Sendable {
    /// False for the `Unsupported` adapter, which `Platform.capabilities` reports.
    var isSupported: Bool { get }
    /// Whether the row belongs on this machine, such as Automation only when iTerm2 is installed.
    func isApplicable(_ permission: SystemPermission) -> Bool
    func status(_ permission: SystemPermission) async -> PermissionStatus
    /// Asks the OS, which shows its prompt when it still can. Does not throw: the caller reads `status` afterwards.
    func request(_ permission: SystemPermission) async
}

extension PermissionProbe {
    package var isSupported: Bool { true }
}

/// Applies to nothing and reports nothing.
package struct UnsupportedPermissionProbe: PermissionProbe {
    package init() {}

    package var isSupported: Bool { false }
    package func isApplicable(_ permission: SystemPermission) -> Bool { false }
    package func status(_ permission: SystemPermission) async -> PermissionStatus { .unavailable }
    package func request(_ permission: SystemPermission) async {}
}
