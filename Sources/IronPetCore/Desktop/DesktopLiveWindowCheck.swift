import Foundation

/// The rules the helper applies to a window it reads or acts on. They are the kept part of the capture rules: blocked apps, password
/// manager apps, pause, lock, private browser windows and the blocked-host list when the address is readable. The helper does not look
/// at an address's scheme and does not need a host, so local files, browser pages, developer tools and extension pages are allowed,
/// and a window whose address cannot be read is allowed too. `CaptureFloor` and `CapturePrivacy.check` keep their rules for capture.
package enum DesktopLiveWindowCheck {
    /// Why the helper does not read a window, or nil. `url` is nil when the address could not be read.
    package static func check(privacy: CapturePrivacy, app: CaptureApp, title: String?, url: String?, now: Date) -> CaptureSkip? {
        if let skip = privacy.checkApp(app, now: now) { return skip }
        if privacy.isPrivateWindow(app: app, title: title) { return .privateWindow }
        if let skip = hostSkip(url) { return skip }
        return nil
    }

    /// Only the blocked-host list, for an address that has a host. An address without one is not refused.
    package static func hostSkip(_ url: String?) -> CaptureSkip? {
        guard let url, let host = URLComponents(string: url)?.host, !host.isEmpty, CaptureFloor.deniesHost(host) else { return nil }
        return .deniedHost(host.lowercased())
    }

    /// The refusal in plain words. The screen block, the tool error and the Helper log use this one text.
    package static func words(_ skip: CaptureSkip, _ app: CaptureApp) -> String {
        switch skip {
        case .paused: return "Screen reading is paused."
        case .locked: return "The screen is locked."
        case .privateWindow: return "This is a private browser window; the helper does not read it."
        case .deniedHost(let host):
            return CaptureFloor.deniesHost(host) ? "This is a password manager site; the helper does not read it."
                : "This site is on the list of sites ironpet does not read (Settings > Screen)."
        case .deniedApp(let bundleId):
            let lower = bundleId.lowercased()
            if CaptureAppNames.passwordManagerFragments.contains(where: { lower.contains($0) }) { return "\(app.name) is a password manager; the helper does not read it." }
            if CaptureFloor.deniesApp(bundleId) { return "\(app.name) is a protected app; the helper does not read it." }
            return "\(app.name) is excluded in Settings > Screen."
        case .unsafeURL, .noWindow, .noText: return "The helper does not read this window."
        }
    }

    /// Whether a failure text is one of the refusals above (or the older "does not read or act on" form).
    package static func isRefusal(_ text: String) -> Bool {
        text.contains("the helper does not read it.") || text.contains("is excluded in Settings > Screen.") || text.contains("Screen reading is paused.")
            || text.contains("The screen is locked.") || text.contains("ironpet does not read or act on") || text.contains("ironpet does not operate")
    }

    /// The password field refusal, for a typing tool.
    package static let passwordField = "That is a password field; the helper never types into it."
}
