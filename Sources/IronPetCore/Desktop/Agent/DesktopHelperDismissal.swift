import Foundation

/// Keeps a closed helper closed. The user's x or the main agent's `desktop_helper_stop` dismisses it; a late state change that calls
/// the controller's `refresh()` must not bring it back. The next request, the shortcut or `desktop_do` shows it again.
package struct DesktopHelperDismissal: Equatable {
    package private(set) var dismissed = false

    package init() {}

    package mutating func dismiss() { dismissed = true }

    /// A new request starts: the shortcut, a spoken request or `desktop_do`.
    package mutating func requestStarted() { dismissed = false }

    /// Whether the avatar may show in this look.
    package func showsAvatar(look: DesktopAvatarLook) -> Bool { !dismissed && look != .off }
}
