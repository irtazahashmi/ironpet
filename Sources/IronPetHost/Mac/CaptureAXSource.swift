import AppKit
import ApplicationServices
import IronPetCore

/// The macOS source. Signals come from the workspace (app switches), Accessibility notifications (window focus and title changes) and
/// global event monitors (key, scroll and click, as timing only: no key is read). A read is one budgeted walk of the focused window.
///
/// Nothing is requested until `CaptureService` starts it, so with the master switch off no permission prompt appears.
/// The window server id of an accessibility window element. It is a long-standing private symbol of HIServices that most
/// window managers use; without it OCR is skipped, never pointed at another window.
@_silgen_name("_AXUIElementGetWindow")
package func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

package final class AXCaptureSource: CaptureSource {
    package init() {}

    package static let ownBundleId = Bundle.main.bundleIdentifier ?? "com.ironpet.app"

    /// HIServices keeps the pointer it receives in `AXObserverAddNotification`, so these are bridged once and held for the life of the
    /// process. Always pass these instances, never a fresh bridge.
    package static let notifications: [CFString] = ["AXFocusedWindowChanged", "AXMainWindowChanged", "AXTitleChanged"].map { $0 as NSString as CFString }

    private let lock = NSLock()
    private var onSignal: ((CaptureSignal) -> Void)?
    private lazy var host = AXObserverHost(attach: Self.observe, onEvent: { [weak self] in self?.emit(.windowFocus) })
    private var activation: NSObjectProtocol?
    private var monitors: [Any] = []
    private var webBundles: [String: Bool] = [:]

    // MARK: Lifecycle

    package func start(onSignal: @escaping (CaptureSignal) -> Void) {
        lock.withLock { self.onSignal = onSignal }
        host.start()
        DispatchQueue.main.async { [self] in
            guard activation == nil else { return }
            activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, let app = Self.app(running) else { return }
                self?.attach(to: app)
                if app.bundleId != Self.ownBundleId { self?.emit(.appSwitch) }
            }
            let mask: NSEvent.EventTypeMask = [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown]
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
                switch event.type {
                case .keyDown: self?.emit(.key)
                case .scrollWheel: self?.emit(.scroll)
                default: self?.emit(.click)
                }
            }) { monitors.append(monitor) }
            if let front = NSWorkspace.shared.frontmostApplication.flatMap(Self.app) { attach(to: front) }
        }
    }

    package func stop() {
        lock.withLock { onSignal = nil }
        DispatchQueue.main.async { [self] in
            if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
            activation = nil
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            monitors = []
            host.stop()
        }
    }

    private func emit(_ signal: CaptureSignal) {
        let callback = lock.withLock { onSignal }
        callback?(signal)
    }

    private func attach(to app: CaptureApp) {
        host.detach()
        guard app.bundleId != Self.ownBundleId, isTrusted else { return }
        host.attach(to: app.pid)
    }

    /// Runs on the host's thread. The callback runs there too, so the teardown cannot overlap it.
    private static func observe(pid: pid_t, fire: @escaping () -> Void) -> (() -> Void)? {
        final class Context {
            let fire: () -> Void
            init(_ fire: @escaping () -> Void) { self.fire = fire }
        }
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<Context>.fromOpaque(refcon).takeUnretainedValue().fire()
        }
        var created: AXObserver?
        guard AXObserverCreate(pid, callback, &created) == .success, let observer = created else { return nil }
        let element = AXUIElementCreateApplication(pid)
        let context = Unmanaged.passRetained(Context(fire))
        for name in notifications { AXObserverAddNotification(observer, element, name, context.toOpaque()) }
        let source = AXObserverGetRunLoopSource(observer)
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .defaultMode)
        // The closure holds the observer, so it lives until the teardown has run.
        return {
            CFRunLoopSourceInvalidate(source)
            CFRunLoopRemoveSource(loop, source, .defaultMode)
            for name in notifications { AXObserverRemoveNotification(observer, element, name) }
            context.release()
        }
    }

    // MARK: Apps

    private static func app(_ running: NSRunningApplication) -> CaptureApp? {
        guard let bundleId = running.bundleIdentifier else { return nil }
        return CaptureApp(bundleId: bundleId, name: running.localizedName ?? bundleId, pid: running.processIdentifier)
    }

    package var isTrusted: Bool { AXIsProcessTrusted() }

    package func frontmostApp() -> CaptureApp? { NSWorkspace.shared.frontmostApplication.flatMap(Self.app) }

    private func isWebApp(_ app: CaptureApp) -> Bool {
        guard let url = NSRunningApplication(processIdentifier: app.pid)?.bundleURL else { return false }
        lock.lock()
        defer { lock.unlock() }
        if let known = webBundles[url.path] { return known }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent("Contents/Frameworks").path)) ?? []
        // A browser does not ship the Electron framework, so it is known by its bundle id.
        let bundleId = Bundle(url: url)?.bundleIdentifier ?? ""
        let web = CaptureFloor.isBrowser(bundleId) || frameworks.contains { name in
            let lower = name.lowercased()
            return lower == "electron framework.framework" || lower == "chromium embedded framework.framework"
        }
        webBundles[url.path] = web
        return web
    }

    // MARK: Reading

    package final class Budget {
        package let maxNodes: Int
        package let deadline: TimeInterval
        package var nodes = 0
        /// When set, `convert` appends each element it returns, in pre-order, so a caller can act on the element behind a node.
        package var elements: [AXUIElement]?
        package init(_ budget: CaptureReadBudget, keepElements: Bool = false) {
            if keepElements { elements = [] }
            maxNodes = budget.maxNodes
            deadline = ProcessInfo.processInfo.systemUptime + budget.maxTime
        }

        package func allow() -> Bool {
            if nodes >= maxNodes || ProcessInfo.processInfo.systemUptime > deadline { return false }
            nodes += 1
            return true
        }
    }

    /// The application element, with the messaging timeout set and, for a Chromium or Electron app, the switch that makes it build its page tree.
    package func appElement(for app: CaptureApp) -> AXUIElement {
        let element = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        // Chromium and Electron build their page tree only for a client that asks.
        if isWebApp(app) {
            AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            // A browser builds the full page tree, with the buttons of a React form, only for this switch too.
            AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        return element
    }

    package func readFocusedWindow(of app: CaptureApp, budget: CaptureReadBudget) -> WindowRead? {
        guard isTrusted else { return nil }
        let element = appElement(for: app)
        guard let window = Self.element(element, "AXFocusedWindow") ?? Self.element(element, "AXMainWindow") ?? Self.elements(element, "AXWindows").first else { return nil }
        let tracker = Budget(budget)
        guard let root = Self.convert(window, depth: 0, budget: tracker) else { return nil }
        let title = Self.string(window, "AXTitle").flatMap { $0.isEmpty ? nil : $0 }
        var id: CGWindowID = 0
        let windowID = _AXUIElementGetWindow(window, &id) == .success && id != 0 ? id : nil
        return WindowRead(app: app, title: title, url: nil, root: root, windowID: windowID)
    }

    /// Like `readFocusedWindow`, but first opens the collapsed messages and quoted text of the current conversation, so they are read
    /// in full, and closes exactly what it opened afterwards (`ThreadExpansion`).
    package func readFocusedWindowExpanding(of app: CaptureApp, budget: CaptureReadBudget) -> WindowRead? {
        guard isTrusted else { return nil }
        let element = appElement(for: app)
        guard let window = Self.element(element, "AXFocusedWindow") ?? Self.element(element, "AXMainWindow") ?? Self.elements(element, "AXWindows").first else { return nil }
        let first = Budget(budget, keepElements: true)
        guard let firstRoot = Self.convert(window, depth: 0, budget: first) else { return nil }
        let handles = first.elements ?? []
        let items: [any Expandable] = ReplyDraft.expandCandidates(in: firstRoot).compactMap { handles.indices.contains($0) ? AXDisclosure(handles[$0]) : nil }
        // With nothing to open, the first read is the answer; a second read would only repeat the work.
        let root: AXNode? = items.isEmpty ? firstRoot : ThreadExpansion.withExpanded(items) { Self.convert(window, depth: 0, budget: Budget(budget)) }
        guard let root else { return nil }
        let title = Self.string(window, "AXTitle").flatMap { $0.isEmpty ? nil : $0 }
        var id: CGWindowID = 0
        let windowID = _AXUIElementGetWindow(window, &id) == .success && id != 0 ? id : nil
        return WindowRead(app: app, title: title, url: nil, root: root, windowID: windowID)
    }

    package func recognizeFocusedWindow(of app: CaptureApp, windowID: UInt32?) -> [String]? {
        guard let windowID else { return nil }
        return ScreenOCR.recognizeWindow(id: windowID, ownedBy: app.pid)
    }

    // MARK: AX helpers

    package static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    package static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let list = value as? [AnyObject] else { return [] }
        return list.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    package static func string(_ el: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value else { return nil }
        return text(value)
    }

    package static func text(_ value: CFTypeRef) -> String? {
        if let string = value as? String { return string }
        if CFGetTypeID(value) == CFURLGetTypeID() { return (value as! CFURL as URL).absoluteString }
        if let number = value as? NSNumber { return number.stringValue }
        if CFGetTypeID(value) == CFDateGetTypeID() { return dateText(value as! Date) }
        return nil
    }

    /// A date value as the agent reads and writes it: local time, "2026-12-17 14:00".
    package static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// The attribute that lists only the on-screen children of a native list-like element. Asking for all rows makes a view-based
    /// table build the ones off screen, which can scroll it and fire more events.
    private static func visibleChildrenAttribute(role: String) -> String? {
        switch role {
        case "AXTable", "AXOutline": return "AXVisibleRows"
        case "AXList", "AXGrid", "AXBrowser": return "AXVisibleChildren"
        default: return nil
        }
    }

    /// Reads one element and its subtree. A secure field is read for role and subrole only, so its value, selection and children never
    /// enter this process's memory. A control that the text walk drops is read for its name and nothing under it.
    package static func convert(_ el: AXUIElement, depth: Int, budget: Budget) -> AXNode? {
        guard depth <= 64, budget.allow() else { return nil }
        budget.elements?.append(el)
        var head: CFArray?
        AXUIElementCopyMultipleAttributeValues(el, ["AXRole", "AXSubrole"] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &head)
        let headValues = (head as? [AnyObject]) ?? []
        let roleName = headValues.first.flatMap { text($0) } ?? "?"
        let subrole = headValues.count > 1 ? text(headValues[1]) : nil
        var node = AXNode(role: roleName.hasPrefix("AX") ? String(roleName.dropFirst(2)) : roleName,
                          subrole: subrole.map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 })
        if node.isSecure { return node }
        // A control is read for its name, which can be the only place a message's author is, but nothing under it is read.
        let control = CaptureText.chromeRoles.contains(node.role) || node.subrole.map(CaptureText.chromeSubroles.contains) == true

        let visible = visibleChildrenAttribute(role: roleName)
        var names = ["AXTitle", "AXValue", "AXDescription", "AXHidden", "AXDOMIdentifier", "AXARIALive", "AXFocused", "AXExpanded", "AXHasPopup"]
        if !control { names.append(visible ?? "AXChildren") }
        if roleName == "AXWebArea" { names.append("AXURL") }
        if roleName == "AXDateTimeArea" { names.append("AXDateTimeComponents") }
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        let values = (raw as? [AnyObject]) ?? []
        func get(_ name: String) -> CFTypeRef? {
            guard let index = names.firstIndex(of: name), index < values.count else { return nil }
            let value = values[index]
            // An attribute the element lacks comes back as an AXValue of type axError.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return value
        }
        node.title = get("AXTitle").flatMap { text($0) }
        node.value = get("AXValue").flatMap { text($0) }
        node.description = get("AXDescription").flatMap { text($0) }
        node.hidden = (get("AXHidden") as? NSNumber)?.boolValue ?? false
        node.domId = get("AXDOMIdentifier").flatMap { text($0) }
        node.ariaLive = get("AXARIALive").flatMap { text($0) }
        node.focused = (get("AXFocused") as? NSNumber)?.boolValue ?? false
        // The date picker's element flags: year, month and day bits 0xE0 and 0xC0, hour, minute and second bits 0x0E and 0x0C.
        if let flags = (get("AXDateTimeComponents") as? NSNumber)?.intValue {
            let date = flags & 0x00E0 != 0, time = flags & 0x000E != 0
            node.dateParts = date && time ? "date and time" : date ? "date" : time ? "time" : nil
        }
        node.expanded = (get("AXExpanded") as? NSNumber)?.boolValue
        // `AXHasPopup` is a flag in some apps and the popup's kind ("menu", "listbox") in web views.
        if let popup = get("AXHasPopup") {
            node.hasPopup = (popup as? NSNumber)?.boolValue ?? text(popup).map { !$0.isEmpty && $0.lowercased() != "false" && $0.lowercased() != "none" } ?? false
        }
        if node.hidden || control { return node }
        node.url = get("AXURL").flatMap { text($0) }

        var children: [AnyObject]?
        if let list = get(visible ?? "AXChildren") as? [AnyObject] { children = list }
        else if visible != nil {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, "AXChildren" as CFString, &value) == .success { children = value as? [AnyObject] }
        }
        for child in children ?? [] where CFGetTypeID(child) == AXUIElementGetTypeID() {
            guard let converted = convert(child as! AXUIElement, depth: depth + 1, budget: budget) else { break }
            node.children.append(converted)
        }
        return node
    }
}

/// A collapsed disclosure control. It is opened by setting `AXExpanded` when the app allows that, and closed the same way. It is never
/// pressed and receives no other action. When `AXExpanded` is not settable it is left as it is.
private struct AXDisclosure: Expandable {
    package let element: AXUIElement
    package init(_ element: AXUIElement) { self.element = element }

    package func expand() -> Bool { set(true) }
    package func collapse() { _ = set(false) }

    private func set(_ open: Bool) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, "AXExpanded" as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, "AXExpanded" as CFString, open as CFBoolean) == .success
    }
}
