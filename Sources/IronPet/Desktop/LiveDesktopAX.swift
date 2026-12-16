import AppKit
import ApplicationServices
import IronPetCore

/// The macOS implementation. It reads through `AXCaptureSource`, so the live tree has the same node and time budgets, the same
/// Chromium and Electron switch and the same secure field rule as screen capture.
final class LiveDesktopAX: DesktopAX {
    private final class Box { let element: AXUIElement; init(_ element: AXUIElement) { self.element = element } }

    private let source = AXCaptureSource()
    private let targets = DesktopTargetApp()
    private var activationObserver: NSObjectProtocol?

    init() {
        remember(NSWorkspace.shared.frontmostApplication)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            self?.remember(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    deinit { activationObserver.map { NSWorkspace.shared.notificationCenter.removeObserver($0) } }

    private func captureApp(_ app: NSRunningApplication) -> CaptureApp? {
        app.bundleIdentifier.map { CaptureApp(bundleId: $0, name: app.localizedName ?? $0, pid: app.processIdentifier) }
    }

    private func remember(_ app: NSRunningApplication?) {
        let own = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        targets.activated(app.flatMap(captureApp), isOwn: own)
    }

    var isTrusted: Bool { AXIsProcessTrusted() }
    var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    func runningApp(matching query: String) -> CaptureApp? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        func make(_ app: NSRunningApplication) -> CaptureApp {
            CaptureApp(bundleId: app.bundleIdentifier ?? "", name: app.localizedName ?? app.bundleIdentifier ?? "", pid: app.processIdentifier)
        }
        if let exact = apps.first(where: { $0.bundleIdentifier?.lowercased() == wanted || $0.localizedName?.lowercased() == wanted }) { return make(exact) }
        return apps.first { $0.localizedName?.lowercased().contains(wanted) == true }.map(make)
    }

    func frontmostApp() -> CaptureApp? {
        let own = ProcessInfo.processInfo.processIdentifier
        let frontApp = NSWorkspace.shared.frontmostApplication
        // An app in front that cannot be controlled (no bundle id) is not a reason to work on an older one.
        if let frontApp, frontApp.processIdentifier != own, captureApp(frontApp) == nil { return nil }
        let front = frontApp.flatMap { $0.processIdentifier == own ? nil : captureApp($0) }
        return targets.target(front: front) { app in
            NSRunningApplication(processIdentifier: app.pid).map { !$0.isTerminated && $0.bundleIdentifier == app.bundleId } ?? false
        }
    }

    func windows(of app: CaptureApp) -> [DesktopWindowInfo] {
        guard isTrusted else { return [] }
        let root = source.appElement(for: app)
        let focused = AXCaptureSource.element(root, "AXFocusedWindow") ?? AXCaptureSource.element(root, "AXMainWindow")
        return AXCaptureSource.elements(root, "AXWindows").map { window in
            var id: CGWindowID = 0
            let windowID = _AXUIElementGetWindow(window, &id) == .success && id != 0 ? id : nil
            let title = AXCaptureSource.string(window, "AXTitle").flatMap { $0.isEmpty ? nil : $0 }
            return DesktopWindowInfo(title: title, windowID: windowID, focused: focused.map { CFEqual($0, window) } ?? false, element: Box(window))
        }
    }

    func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? {
        guard let element = ax(window.element) else { return nil }
        let tracker = AXCaptureSource.Budget(budget, keepElements: true)
        guard let root = AXCaptureSource.convert(element, depth: 0, budget: tracker) else { return nil }
        return DesktopRead(app: app, window: window, root: root, elements: (tracker.elements ?? []).map { Box($0) })
    }

    func attributes(of element: DesktopElement) -> AXNode? {
        guard let el = ax(element) else { return nil }
        var head: CFArray?
        let names = ["AXRole", "AXSubrole", "AXTitle", "AXValue", "AXDescription"]
        guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &head) == .success,
              let values = head as? [AnyObject], values.count == names.count else { return nil }
        func get(_ index: Int) -> String? {
            let value = values[index]
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return AXCaptureSource.text(value)
        }
        guard let role = get(0) else { return nil }
        func bare(_ text: String) -> String { text.hasPrefix("AX") ? String(text.dropFirst(2)) : text }
        var node = AXNode(role: bare(role), subrole: get(1).map(bare))
        // A secure field is never read, here or anywhere.
        if node.isSecure { return node }
        node.title = get(2)
        node.value = get(3)
        node.description = get(4)
        return node
    }

    func actions(of element: DesktopElement) -> [String] {
        guard let el = ax(element) else { return [] }
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    func perform(_ action: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementPerformAction(el, action as CFString) == .success
    }

    func isSettable(_ attribute: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, attribute as CFString, &settable) == .success && settable.boolValue
    }

    func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementSetAttributeValue(el, attribute as CFString, text as CFString) == .success
    }

    func focus(_ element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, "AXRole" as CFString, &role)
        if role as? String == "AXWindow" {
            let raised = AXUIElementPerformAction(el, "AXRaise" as CFString) == .success
            let main = AXUIElementSetAttributeValue(el, "AXMain" as CFString, kCFBooleanTrue) == .success
            return raised || main
        }
        return AXUIElementSetAttributeValue(el, "AXFocused" as CFString, kCFBooleanTrue) == .success
    }

    func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? {
        guard let id = window.windowID, let image = ScreenOCR.screenshot(ofWindow: id, ownedBy: app.pid) else { return nil }
        return NSBitmapImageRep(cgImage: Self.scaled(image, longEdge: 1_600)).representation(using: .png, properties: [:])
    }

    /// The image, smaller when its long edge is over `longEdge`, so a window picture stays a size an agent can take in.
    static func scaled(_ image: CGImage, longEdge: Int) -> CGImage {
        let long = max(image.width, image.height)
        guard long > longEdge else { return image }
        let factor = Double(longEdge) / Double(long)
        let width = max(1, Int(Double(image.width) * factor)), height = max(1, Int(Double(image.height) * factor))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    func children(of element: DesktopElement) -> [DesktopElement] {
        guard let el = ax(element) else { return [] }
        var list = AXCaptureSource.elements(el, "AXChildren")
        if list.isEmpty { list = AXCaptureSource.elements(el, "AXContents") }
        return list.map { Box($0) }
    }

    func boolean(_ attribute: String, of element: DesktopElement) -> Bool? {
        guard let el = ax(element) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &value) == .success, let value else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return CFBooleanGetValue((value as! CFBoolean)) }
        return (value as? NSNumber)?.boolValue
    }

    func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementSetAttributeValue(el, attribute as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef) == .success
    }

    func isFrontmost(_ app: CaptureApp) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid }

    func activate(_ app: CaptureApp) {
        NSRunningApplication(processIdentifier: app.pid)?.activate()
        // Activation is asynchronous. A short wait lets the app take the keyboard focus before the keys arrive.
        Thread.sleep(forTimeInterval: 0.2)
    }

    func focusedElement(of app: CaptureApp) -> DesktopElement? {
        AXCaptureSource.element(source.appElement(for: app), "AXFocusedUIElement").map { Box($0) }
    }

    func post(_ stroke: DesktopKeyStroke, to app: CaptureApp) -> Bool {
        // A private source keeps the key state of the real keyboard out of the event. postToPid sends to this process only.
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.keyCode), keyDown: false) else { return false }
        let flags = CGEventFlags(rawValue: stroke.flags.rawValue)
        down.flags = flags
        up.flags = flags
        down.postToPid(app.pid)
        Thread.sleep(forTimeInterval: 0.02)
        up.postToPid(app.pid)
        return true
    }

    func typeText(_ text: String, to app: CaptureApp) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        // Each character goes as a key event that carries its own Unicode string, so the layout does not matter. Chunks stay short because
        // a key event holds a limited number of UTF-16 units.
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            let chunk = Array(units[index..<min(index + 16, units.count)])
            index += chunk.count
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.postToPid(app.pid)
            Thread.sleep(forTimeInterval: 0.01)
            up.postToPid(app.pid)
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    func frame(of element: DesktopElement) -> DesktopRect? {
        guard let el = ax(element) else { return nil }
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXPosition" as CFString, &position) == .success, let position,
              AXUIElementCopyAttributeValue(el, "AXSize" as CFString, &size) == .success, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return DesktopRect(x: origin.x, y: origin.y, width: extent.width, height: extent.height)
    }

    func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(source.appElement(for: app), Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        return Box(hit)
    }

    func post(_ events: [DesktopMouseEvent], to app: CaptureApp) -> DesktopMouseOutcome {
        // A private source keeps the state of the real mouse out of the events. postToPid sends to this process only, so the pointer stays.
        let source = CGEventSource(stateID: .privateState)
        var built: [CGEvent] = []
        for event in events {
            let type: CGEventType
            switch (event.phase, event.button) {
            case (.move, _): type = .mouseMoved
            case (.drag, .left): type = .leftMouseDragged
            case (.drag, .right): type = .rightMouseDragged
            case (.down, .left): type = .leftMouseDown
            case (.up, .left): type = .leftMouseUp
            case (.down, .right): type = .rightMouseDown
            case (.up, .right): type = .rightMouseUp
            }
            let button: CGMouseButton = event.button == .right ? .right : .left
            guard let cg = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: event.point.x, y: event.point.y), mouseButton: button) else {
                return .failed
            }
            cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
            if event.phase != .move { cg.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickState)) }
            built.append(cg)
        }
        for cg in built {
            cg.postToPid(app.pid)
            Thread.sleep(forTimeInterval: 0.02)
        }
        return .posted(cursorMoved: false)
    }

    var pointerDriver: DesktopPointerDriver? { LiveSystemPointer.shared }

    func scroll(_ direction: DesktopScrollDirection, lines: Int, at point: DesktopPoint, to app: CaptureApp) -> DesktopMouseOutcome {
        let source = CGEventSource(stateID: .privateState)
        // Wheel 1 is vertical and positive scrolls up. Wheel 2 is horizontal and positive scrolls left.
        let vertical: Int32, horizontal: Int32
        switch direction {
        case .up: (vertical, horizontal) = (Int32(lines), 0)
        case .down: (vertical, horizontal) = (-Int32(lines), 0)
        case .left: (vertical, horizontal) = (0, Int32(lines))
        case .right: (vertical, horizontal) = (0, -Int32(lines))
        }
        guard let cg = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return .failed }
        cg.location = CGPoint(x: point.x, y: point.y)
        cg.postToPid(app.pid)
        return .posted(cursorMoved: false)
    }

    private func ax(_ element: DesktopElement) -> AXUIElement? { (element as? Box)?.element }
}

/// The real pointer. Events go to the HID tap, so the window server and the apps see a user's mouse: drag tracking in many apps follows the real
/// pointer and the button state, and ignores events posted to one process. Every event carries `DesktopInputGuard.ownEventMarker`.
final class LiveSystemPointer: DesktopPointerDriver {
    static let shared = LiveSystemPointer()

    private let source = CGEventSource(stateID: .privateState)

    func location() -> DesktopPoint? { CGEvent(source: nil).map { DesktopPoint(x: $0.location.x, y: $0.location.y) } }

    func post(_ event: DesktopMouseEvent) -> Bool {
        let type: CGEventType
        switch (event.phase, event.button) {
        case (.move, _): type = .mouseMoved
        case (.drag, .left): type = .leftMouseDragged
        case (.drag, .right): type = .rightMouseDragged
        case (.down, .left): type = .leftMouseDown
        case (.up, .left): type = .leftMouseUp
        case (.down, .right): type = .rightMouseDown
        case (.up, .right): type = .rightMouseUp
        }
        let button: CGMouseButton = event.button == .right ? .right : .left
        guard let cg = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: event.point.x, y: event.point.y), mouseButton: button) else {
            return false
        }
        cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
        if event.phase != .move { cg.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickState)) }
        cg.setIntegerValueField(.eventSourceUserData, value: DesktopInputGuard.ownEventMarker)
        cg.post(tap: .cghidEventTap)
        return true
    }

    func warp(to point: DesktopPoint) {
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: point.y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func pause(_ seconds: TimeInterval) { if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } }

    func display(at point: DesktopPoint) -> DesktopDisplay? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: point.x, y: point.y), 1, &id, &count) == .success, count > 0 else { return nil }
        let bounds = CGDisplayBounds(id)
        let scale = CGDisplayCopyDisplayMode(id).map { bounds.width > 0 ? Double($0.pixelWidth) / bounds.width : 1 } ?? 1
        return DesktopDisplay(id: id, frame: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), scale: scale)
    }
}

final class LiveDesktopOpener: DesktopOpener {
    func frontmostBrowser() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier.flatMap { CaptureFloor.isBrowser($0) ? $0 : nil }
    }

    func browser(matching query: String) -> (bundleId: String, name: String)? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        func name(_ bundleId: String, _ url: URL?) -> String {
            url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? bundleId
        }
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> (String, String)? in
            guard let id = app.bundleIdentifier, CaptureFloor.isBrowser(id) else { return nil }
            return (id, app.localizedName ?? id)
        }
        if let hit = running.first(where: { $0.0.lowercased() == wanted || $0.1.lowercased() == wanted }) { return hit }
        // Not running: a known browser id that is installed, or an installed one whose name matches.
        let installed = CaptureFloor.browsers.compactMap { id -> (String, String)? in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { (id, name(id, $0)) }
        }
        return installed.first(where: { $0.0 == wanted || $0.1.lowercased() == wanted })
            ?? running.first(where: { $0.1.lowercased().contains(wanted) }) ?? installed.first(where: { $0.1.lowercased().contains(wanted) })
    }

    func navigate(_ url: URL, inBrowser bundleId: String) -> Bool {
        // Browsers script their front tab, with "active tab" or "current tab" as the word. The first use asks the user for Automation access.
        let address = url.absoluteString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        for tab in ["active tab", "current tab"] {
            var error: NSDictionary?
            guard let script = NSAppleScript(source: "tell application id \"\(bundleId)\" to set URL of \(tab) of front window to \"\(address)\"") else { continue }
            script.executeAndReturnError(&error)
            if error == nil { return true }
        }
        return false
    }

    func open(_ url: URL, inBrowser bundleId: String?) -> Bool {
        guard let bundleId else { return NSWorkspace.shared.open(url) }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return false }
        let done = DispatchSemaphore(value: 0)
        var opened = false
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { running, error in
            opened = running != nil && error == nil
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success && opened
    }
}
