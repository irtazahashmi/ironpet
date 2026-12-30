import Foundation

/// Why a window was not stored.
package enum CaptureSkip: Error, Equatable, CustomStringConvertible {
    case paused
    /// A private browser window.
    case privateWindow
    case locked
    case deniedApp(String)
    case deniedHost(String)
    /// A URL that may not be stored: malformed, without a host, a local or browser-internal scheme, or anything but http(s) in a
    /// browser. Fails closed.
    case unsafeURL
    case noWindow
    /// The window has no readable text, and the screenshot fallback is off or not allowed.
    case noText

    package var description: String {
        switch self {
        case .paused: return "paused"
        case .privateWindow: return "a private browser window"
        case .locked: return "the screen is locked"
        case .deniedApp(let app): return "app \(app) is on the deny list"
        case .deniedHost(let host): return "host \(host) is on the deny list"
        case .unsafeURL: return "the url is not an address ironpet may store"
        case .noWindow: return "no window to read"
        case .noText: return "nothing readable in the window"
        }
    }
}

/// The hard floor: Swift checks that run no matter what a setting says. The user's deny list adds to it and cannot remove from it.
package enum CaptureFloor {
    /// What the screen shows while the Mac is locked. It is in `appFragments` too.
    package static let loginWindow = "com.apple.loginwindow"
    /// The Dock owns windows too, but never one a request works on.
    package static let dock = "com.apple.dock"

    /// Exact bundle ids, or a fragment to look for inside the lowercase bundle id.
    package static let appFragments = [
        "1password", "onepassword", "bitwarden", "lastpass", "dashlane", "keepersecurity", "keepassxc", "enpass", "me.proton.pass",
        "com.apple.keychainaccess", "com.apple.passwords", "com.apple.loginwindow", "com.apple.securityagent",
        "com.apple.accessibility.universalaccessauthwarn", "com.apple.usernotificationcenter", "com.apple.systempreferences",
        "com.okta.mobile", "authy", "com.proxyman", "com.xk72.charles",
        // Windows and Linux: password managers, system security prompts and lock screens.
        "keepass", "nordpass", "roboform", "seahorse", "gnome-keyring", "gcr-prompter", "pinentry", "polkit", "consent.exe", "credentialuibroker", "lockapp.exe", "logonui.exe", "gnome-screensaver", "xscreensaver", "swaylock", "gtklock", "i3lock", "hyprlock",
    ]

    /// Windows programs by process name, lowercase and without .exe, matched whole. `appFragments` apply to them too.
    package static let windowsApps = [
        "1password", "bitwarden", "keepass", "keepassxc", "lastpass", "dashlane", "keeper", "keeperpasswordmanager", "enpass", "protonpass",
        "credentialuibroker", "consent", "logonui", "lockapp", "sechealthui",
    ]

    /// Windows browsers by process name as above. A window of one of them whose title says it is private is refused.
    package static let windowsBrowsers = ["msedge", "chrome", "firefox", "brave", "opera", "vivaldi", "arc", "zen"]

    /// A Windows program's name as the lists spell it: lowercase, without a trailing .exe.
    package static func windowsKey(_ app: String) -> String {
        let lower = app.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasSuffix(".exe") ? String(lower.dropLast(4)) : lower
    }

    /// "example.com" or "*.example.com" (the host and everything below it).
    package static let hostPatterns = ["*.1password.com", "*.bitwarden.com", "*.lastpass.com", "*.dashlane.com", "*.keepersecurity.com", "pass.proton.me"]

    /// Never stored from any app: local files, inline documents and browser-internal pages.
    package static let blockedSchemes: Set<String> = [
        "file", "data", "javascript", "blob", "about", "view-source", "chrome", "chrome-extension", "chrome-untrusted", "devtools", "edge",
        "brave", "vivaldi", "opera", "arc", "moz-extension", "resource", "safari-web-extension", "webkit-extension",
    ]

    /// Browsers, lowercase. Only http(s) pages are stored from these.
    package static let browsers: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.beta", "com.google.chrome.dev",
        "com.google.chrome.canary", "org.chromium.chromium", "com.microsoft.edgemac", "com.microsoft.edgemac.beta", "com.microsoft.edgemac.dev",
        "com.brave.browser", "com.brave.browser.beta", "com.brave.browser.nightly", "company.thebrowser.browser", "company.thebrowser.dia",
        "com.vivaldi.vivaldi", "com.operasoftware.opera", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "app.zen-browser.zen", "com.kagi.kagimacos", "com.duckduckgo.macos.browser",
        // Windows (the executable name) and Linux (the desktop id or process name).
        "chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "vivaldi.exe", "opera.exe", "iexplore.exe", "arc.exe", "zen.exe", "librewolf.exe", "chromium", "chromium-browser", "google-chrome", "microsoft-edge", "brave-browser", "vivaldi-stable", "firefox", "firefox-esr", "opera", "librewolf", "zen-browser", "org.gnome.epiphany", "org.kde.falkon", "chrome", "msedge", "brave", "vivaldi-bin", "firefox-bin",
    ]

    /// An app id or a list entry as the lists compare it: lowercase, without one trailing ".exe". A Windows program is "msedge.exe"
    /// to the desktop app's reader and "msedge" in some lists, and both name the same app.
    package static func appKey(_ id: String) -> String {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(".exe") ? String(lower.dropLast(4)) : lower
    }

    private static let browserKeys = Set(browsers.map { appKey($0) })

    package static func isBrowser(_ bundleId: String) -> Bool { browserKeys.contains(appKey(bundleId)) }

    /// An app id in one form, whichever computer read it. Same as `appKey`.
    package static func canonicalAppID(_ id: String) -> String { appKey(id) }

    package static func deniesApp(_ bundleId: String) -> Bool {
        let key = appKey(bundleId)
        return appFragments.contains { key.contains(appKey($0)) } || windowsApps.contains(key)
    }

    package static func deniesHost(_ host: String) -> Bool {
        hostPatterns.contains { CaptureURL.hostMatches(host, $0) }
    }

    /// A URL needs a host. In a browser it must be http(s), so local files and settings pages stay out. Other apps that render their UI
    /// in a web view (Electron, Tauri) may use their own scheme, but never a local, inline or browser-internal one.
    package static func checkURL(bundleId: String, raw: String) -> CaptureSkip? {
        guard let components = URLComponents(string: raw), let scheme = components.scheme?.lowercased(), !scheme.isEmpty else { return .unsafeURL }
        let web = scheme == "http" || scheme == "https"
        if !web && (isBrowser(bundleId) || blockedSchemes.contains(scheme)) { return .unsafeURL }
        guard let host = components.host, !host.isEmpty else { return .unsafeURL }
        if deniesHost(host) { return .deniedHost(host.lowercased()) }
        return nil
    }
}

/// The user-controlled capture state: pause and the deny list. Shared across threads. The master switch lives in
/// `CaptureService`; this is what the pet menu changes.
package final class CapturePrivacy {
    package init() {}

    private let lock = NSLock()
    private var pausedUntil: Date?
    private var excludedApps: Set<String> = []
    /// Set by the service from the lock screen and screensaver state.
    private var screenLocked = false
    /// Called after a pause, a resume or a lock change, so the time ledger stops or resumes at that moment and not at the next capture.
    /// Runs on the thread that made the change.
    package var onBlockedChange: (() -> Void)?

    package func pause(for seconds: TimeInterval, now: Date = Date()) {
        lock.lock()
        pausedUntil = now.addingTimeInterval(seconds)
        lock.unlock()
        onBlockedChange?()
    }

    /// Pauses until 06:00 the next local morning.
    package func pauseUntilTomorrow(now: Date = Date(), calendar: Calendar = .current) {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
        lock.lock()
        pausedUntil = tomorrow.addingTimeInterval(6 * 3600)
        lock.unlock()
        onBlockedChange?()
    }

    package func resume() {
        lock.lock()
        pausedUntil = nil
        lock.unlock()
        onBlockedChange?()
    }

    package func setScreenLocked(_ locked: Bool) {
        lock.lock()
        screenLocked = locked
        lock.unlock()
        onBlockedChange?()
    }

    package func setExcluded(_ apps: [String]) {
        lock.lock()
        excludedApps = Set(apps.map { CaptureFloor.appKey($0) })
        lock.unlock()
    }

    package func isPaused(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let until = pausedUntil, until <= now { pausedUntil = nil }
        return pausedUntil != nil
    }

    /// True while capture is paused or the screen is locked.
    package func isBlocked(now: Date = Date()) -> Bool {
        lock.lock()
        let locked = screenLocked
        lock.unlock()
        return locked || isPaused(now: now)
    }

    package var pausedUntilDate: Date? {
        lock.lock()
        defer { lock.unlock() }
        return pausedUntil
    }

    /// Pause, lock screen, user exclusions and the hard-coded app denylist. Needs only the app, so a stopped or excluded
    /// app is never touched through the accessibility API.
    package func checkApp(_ app: CaptureApp, now: Date = Date()) -> CaptureSkip? {
        if isPaused(now: now) { return .paused }
        lock.lock()
        let isLocked = screenLocked, excluded = excludedApps
        lock.unlock()
        if isLocked { return .locked }
        if CaptureFloor.deniesApp(app.bundleId) { return .deniedApp(app.bundleId) }
        if excluded.contains(CaptureFloor.appKey(app.bundleId)) || excluded.contains(CaptureFloor.appKey(app.name)) {
            return .deniedApp(app.bundleId)
        }
        return nil
    }

    /// Title words that mark a private browser window. A browser does not say so any other way through accessibility.
    package static let privateWindowMarkers = ["private browsing", "incognito", "inprivate", "(private)", "— private", "- private", "private window"]

    package func isPrivateWindow(app: CaptureApp, title: String?) -> Bool {
        guard CaptureFloor.isBrowser(app.bundleId) || app.bundleId.lowercased().contains("browser")
            || CaptureFloor.windowsBrowsers.contains(CaptureFloor.windowsKey(app.bundleId)) else { return false }
        let lower = (title ?? "").lowercased()
        return Self.privateWindowMarkers.contains { lower.contains($0) }
    }

    /// The checks a server runs again on a capture another computer sent: pause, the deny lists, a private browser window and the address.
    /// The sender ran the same rules, and this does not trust it to have. A password field cannot be seen from here, so the sender leaves
    /// its text out and the server never receives it.
    package func checkClient(_ capture: ClientCapture, now: Date = Date()) -> CaptureSkip? {
        let app = CaptureApp(bundleId: capture.app, name: capture.appName)
        if let skip = checkApp(app, now: now) { return skip }
        if isPrivateWindow(app: app, title: capture.title) { return .privateWindow }
        if let url = capture.url, !url.isEmpty { return CaptureFloor.checkURL(bundleId: app.bundleId, raw: url) }
        return CaptureFloor.isBrowser(app.bundleId) ? .unsafeURL : nil
    }

    /// The checks that need the window: a private browser window, and the address.
    package func check(_ read: WindowRead, now: Date = Date()) -> CaptureSkip? {
        if let skip = checkApp(read.app, now: now) { return skip }
        if isPrivateWindow(app: read.app, title: read.title) { return .privateWindow }
        if let url = read.url { return CaptureFloor.checkURL(bundleId: read.app.bundleId, raw: url) }
        // A browser window whose address could not be read might be on a denied host, so it fails closed like a malformed address.
        return CaptureFloor.isBrowser(read.app.bundleId) ? .unsafeURL : nil
    }
}

/// Which kind of app a bundle id or a page address belongs to, for the one rule that needs it: whether pressing Return or a send
/// button posts a message to a person (`DesktopSendGuard`). The lists sit here, with the other app lists, and the desktop code
/// reads only the answers. A kind that is not on a list is not a mistake: the rule then looks at roles and labels, and a field it
/// cannot place makes it ask.
package enum CaptureAppKinds {
    /// Fragments of a lowercase bundle id.
    private static let terminals = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp", "net.kovidgoyal.kitty", "alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.mitchellh.ghostty", "org.tabby", "com.cmuxterm"
    ]

    private static let editors = [
        "com.apple.dt.xcode", "com.microsoft.vscode", "com.vscodium", "com.sublimetext", "com.jetbrains.", "com.apple.textedit", "com.apple.notes",
        "md.obsidian", "dev.zed.zed", "com.panic.nova", "com.macromates.textmate", "org.vim.macvim", "com.microsoft.word", "com.apple.iwork.pages",
        "abnerworks.typora", "com.todesktop.230313mzl4w4u92",
    ]

    /// Assistants that answer the user: a message typed into them goes to a model, not to a person.
    private static let aiChats = ["com.anthropic.claudefordesktop", "com.anthropic.claude", "com.openai.chat", "com.openai.codex", "ai.perplexity"]

    private static let aiChatHosts = [
        "claude.ai", "chatgpt.com", "chat.openai.com", "gemini.google.com", "perplexity.ai", "copilot.microsoft.com", "grok.com", "chat.mistral.ai",
    ]

    private static let mails = ["com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail", "it.bloop.airmail", "com.superhuman", "com.freron.mailmate"]

    private static func has(_ bundleId: String, in fragments: [String]) -> Bool {
        let lower = bundleId.lowercased()
        return !lower.isEmpty && fragments.contains { lower.contains($0) }
    }

    /// ironpet's own bundle ids, helpers and test builds included.
    package static func isOwn(_ bundleId: String) -> Bool { bundleId.lowercased().hasPrefix("com.ironpet") }
    /// A known browser, or a bundle id that calls itself one.
    package static func isBrowserLike(_ bundleId: String) -> Bool { CaptureFloor.isBrowser(bundleId) || bundleId.lowercased().contains("browser") }
    package static func isTerminal(_ bundleId: String) -> Bool { has(bundleId, in: terminals) }
    package static func isEditor(_ bundleId: String) -> Bool { has(bundleId, in: editors) }
    package static func isAIChat(_ bundleId: String) -> Bool { has(bundleId, in: aiChats) }
    package static func isMail(_ bundleId: String) -> Bool { has(bundleId, in: mails) }
    /// The system calendar. Return in the title of one of its entries saves it and sends nothing.
    package static func isCalendar(_ bundleId: String) -> Bool { bundleId.lowercased() == "com.apple.ical" }

    /// Whether a page address is an assistant's chat.
    package static func isAIChatPage(_ url: String) -> Bool {
        guard let host = URLComponents(string: url)?.host?.lowercased() else { return false }
        return aiChatHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
