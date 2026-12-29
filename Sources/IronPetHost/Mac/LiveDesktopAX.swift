import AppKit
import ApplicationServices
import IronPetCore

/// The macOS implementation. It reads through `AXCaptureSource`, so the live tree has the same node and time budgets, the same
/// Chromium and Electron switch and the same secure field rule as screen capture.
package final class LiveDesktopAX: DesktopAX {
    private final class Box { let element: AXUIElement; init(_ element: AXUIElement) { self.element = element } }

    private let source = AXCaptureSource()
    private let targets = DesktopTargetApp()
    private var activationObserver: NSObjectProtocol?

    package init() {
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
        if let app, !own { DesktopAppActivity.shared.noteActivated(app.processIdentifier) }
    }

    package var isTrusted: Bool { AXIsProcessTrusted() }
    package var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    private static func policy(_ app: NSRunningApplication) -> DesktopAppPolicy {
        switch app.activationPolicy {
        case .regular: return .regular
        case .accessory: return .accessory
        default: return .prohibited
        }
    }

    /// The running regular and accessory apps. A menu bar app (accessory) can be in front, so it counts, but the login window never does.
    package func runningApps() -> [CaptureApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let bundleId = app.bundleIdentifier, DesktopAppFilter.accepts(bundleId: bundleId, policy: Self.policy(app)) else { return nil }
            return CaptureApp(bundleId: bundleId, name: app.localizedName ?? bundleId, pid: app.processIdentifier)
        }
    }

    package func runningApp(matching query: String) -> CaptureApp? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        let apps = runningApps()
        if let exact = apps.first(where: { $0.bundleId.lowercased() == wanted || $0.name.lowercased() == wanted }) { return exact }
        switch DesktopNameMatch.resolve(wanted, candidates: apps.map { [$0.name, $0.bundleId] }) {
        case .match(let index): return apps[index]
        case .ambiguous(let indexes): return apps[indexes[0]]
        case .none: return nil
        }
    }

    package var ownAppInFront: Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier }

    package func frontmostApp() -> CaptureApp? {
        let own = ProcessInfo.processInfo.processIdentifier
        let frontApp = NSWorkspace.shared.frontmostApplication
        // An app in front that cannot be controlled (no bundle id) is not a reason to work on an older one.
        if let frontApp, frontApp.processIdentifier != own, captureApp(frontApp) == nil { return nil }
        let front = frontApp.flatMap { $0.processIdentifier == own ? nil : captureApp($0) }
        return targets.target(front: front) { app in
            NSRunningApplication(processIdentifier: app.pid).map { !$0.isTerminated && $0.bundleIdentifier == app.bundleId } ?? false
        }
    }

    /// Policy, hidden state, whether it is in front and when it was last in front, for choosing among several processes of one app.
    package func processInfos() -> [DesktopProcessInfo] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard let bundleId = app.bundleIdentifier, DesktopAppFilter.accepts(bundleId: bundleId, policy: Self.policy(app)) else { return nil }
            return DesktopAppActivity.info(for: app, front: front)
        }
    }

    package var keyPoster: DesktopKeyPoster? { LiveKeyPoster.shared }
    package var volumeReader: DesktopVolumeReader? { LiveOutputVolume.shared }

    package var lastScreenshotProblem: String? { ScreenOCR.lastProblem }

    package func windows(of app: CaptureApp) -> [DesktopWindowInfo] {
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

    package func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? {
        guard let element = ax(window.element) else { return nil }
        let tracker = AXCaptureSource.Budget(budget, keepElements: true)
        guard let root = AXCaptureSource.convert(element, depth: 0, budget: tracker) else { return nil }
        return DesktopRead(app: app, window: window, root: root, elements: (tracker.elements ?? []).map { Box($0) })
    }

    /// Walks the window for secure text fields without building the tree: only the role, the subrole and the children of each element are
    /// asked for, and no text of any element is read. Nil when the budget ran out before the walk ended, or a field has no frame.
    package func secureFields(in window: DesktopWindowInfo, budget: CaptureReadBudget) -> [DesktopRect]? {
        guard let root = ax(window.element) else { return nil }
        let tracker = AXCaptureSource.Budget(budget)
        var frames: [DesktopRect] = []
        var complete = true
        func walk(_ element: AXUIElement, depth: Int) {
            guard complete else { return }
            guard depth <= 64, tracker.allow() else { complete = false; return }
            var head: CFArray?
            AXUIElementCopyMultipleAttributeValues(element, ["AXRole", "AXSubrole", "AXChildren"] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &head)
            let values = (head as? [AnyObject]) ?? []
            func get(_ index: Int) -> CFTypeRef? {
                guard index < values.count else { return nil }
                let value = values[index]
                if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
                return value
            }
            let role = get(0).flatMap { AXCaptureSource.text($0) } ?? ""
            let subrole = get(1).flatMap { AXCaptureSource.text($0) } ?? ""
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                guard let frame = self.frame(of: Box(element)) else { complete = false; return }
                frames.append(frame)
                return
            }
            for child in (get(2) as? [AnyObject]) ?? [] where CFGetTypeID(child) == AXUIElementGetTypeID() {
                walk(child as! AXUIElement, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return complete ? frames : nil
    }

    package func attributes(of element: DesktopElement) -> AXNode? {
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

    package func help(of element: DesktopElement) -> String? {
        guard let el = ax(element) else { return nil }
        return AXCaptureSource.string(el, "AXHelp")
    }

    package func actions(of element: DesktopElement) -> [String] {
        guard let el = ax(element) else { return [] }
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    package func perform(_ action: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementPerformAction(el, action as CFString) == .success
    }

    package func isSettable(_ attribute: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, attribute as CFString, &settable) == .success && settable.boolValue
    }

    package func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementSetAttributeValue(el, attribute as CFString, text as CFString) == .success
    }

    package func dateValue(of element: DesktopElement) -> Date? {
        guard let el = ax(element) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXValue" as CFString, &value) == .success, let value,
              CFGetTypeID(value) == CFDateGetTypeID() else { return nil }
        return value as? Date
    }

    package func setDate(_ date: Date, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementSetAttributeValue(el, "AXValue" as CFString, date as CFDate) == .success
    }

    package func focus(_ element: DesktopElement) -> Bool {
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

    package func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? {
        screenshot(of: window, app: app, longEdge: DesktopImageLimits.claudeStandard.maxLongEdge)
    }

    package func screenshot(of window: DesktopWindowInfo, app: CaptureApp, longEdge: Int) -> Data? {
        guard let id = window.windowID, let image = ScreenOCR.screenshot(ofWindow: id, ownedBy: app.pid) else { return nil }
        return NSBitmapImageRep(cgImage: Self.scaled(image, longEdge: longEdge)).representation(using: .png, properties: [:])
    }

    package func pixelPrint(of window: DesktopWindowInfo, app: CaptureApp) -> DesktopPixelPrint? {
        guard let id = window.windowID, let image = ScreenOCR.screenshot(ofWindow: id, ownedBy: app.pid) else { return nil }
        return Self.pixelGrid(from: image)
    }

    /// The image drawn into `size` x `size` grey cells, top row first. A bitmap context's memory starts at the top row of the picture.
    package static func pixelGrid(from image: CGImage, size: Int = DesktopWaitWatch.gridSize) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 0, count: size * size)
        cells.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return DesktopPixelPrint(width: size, height: size, cells: cells)
    }

    /// The image, smaller when its long edge is over `longEdge`, so a window picture stays a size an agent can take in.
    package static func scaled(_ image: CGImage, longEdge: Int) -> CGImage {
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

    package func children(of element: DesktopElement) -> [DesktopElement] {
        guard let el = ax(element) else { return [] }
        var list = AXCaptureSource.elements(el, "AXChildren")
        if list.isEmpty { list = AXCaptureSource.elements(el, "AXContents") }
        return list.map { Box($0) }
    }

    package func boolean(_ attribute: String, of element: DesktopElement) -> Bool? {
        guard let el = ax(element) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &value) == .success, let value else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return CFBooleanGetValue((value as! CFBoolean)) }
        return (value as? NSNumber)?.boolValue
    }

    package func scrollPosition(of element: DesktopElement) -> Double? {
        guard let el = ax(element) else { return nil }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXVerticalScrollBar" as CFString, &bar) == .success, let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.doubleValue
    }

    package func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool {
        guard let el = ax(element) else { return false }
        return AXUIElementSetAttributeValue(el, attribute as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef) == .success
    }

    package func isFrontmost(_ app: CaptureApp) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid }

    package func activate(_ app: CaptureApp) {
        let running = NSRunningApplication(processIdentifier: app.pid)
        if running?.isHidden == true { running?.unhide() }
        // `activate()` from a background app is honoured only some of the time. Opening the running copy's own bundle with activation
        // is what a launch does and always worked, so it goes first. If the app is not in front after about 300 ms, Accessibility sets
        // AXFrontmost and raises its window.
        if let running, let url = running.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
        } else {
            running?.activate()
        }
        var waited = 0.0
        while waited < 0.3, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
            Thread.sleep(forTimeInterval: 0.05)
            waited += 0.05
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
            running?.activate()
            AXUIElementSetAttributeValue(source.appElement(for: app), "AXFrontmost" as CFString, kCFBooleanTrue)
            if let window = windows(of: app).first(where: { $0.windowID != nil }) { _ = focus(window.element) }
            Thread.sleep(forTimeInterval: 0.3)
        }
        // Activation is asynchronous. A short wait lets the app take the keyboard focus before the keys arrive.
        Thread.sleep(forTimeInterval: 0.2)
    }

    package func focusedElement(of app: CaptureApp) -> DesktopElement? {
        AXCaptureSource.element(source.appElement(for: app), "AXFocusedUIElement").map { Box($0) }
    }

    package func window(containing element: DesktopElement) -> DesktopElement? {
        guard let el = ax(element) else { return nil }
        return AXCaptureSource.element(el, "AXWindow").map { Box($0) }
    }

    package func sameElement(_ a: DesktopElement?, _ b: DesktopElement?) -> Bool {
        if a === b { return true }
        guard let a, let b, let left = ax(a), let right = ax(b) else { return false }
        return CFEqual(left, right)
    }

    package func frame(of element: DesktopElement) -> DesktopRect? {
        guard let el = ax(element) else { return nil }
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXPosition" as CFString, &position) == .success, let position,
              AXUIElementCopyAttributeValue(el, "AXSize" as CFString, &size) == .success, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return DesktopRect(x: origin.x, y: origin.y, width: extent.width, height: extent.height)
    }

    package func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(source.appElement(for: app), Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        return Box(hit)
    }

    package func topWindowOwner(at point: DesktopPoint) -> Int32? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success else { return nil }
        return pid
    }

    package var pointerDriver: DesktopPointerDriver? { LiveSystemPointer.shared }

    package func pointerDriver(source: DesktopDragVariant.Source) -> DesktopPointerDriver? {
        source == .combinedSession ? LiveSystemPointer.combined : LiveSystemPointer.shared
    }

    package func displays() -> [DesktopDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        let all = ids.prefix(Int(count)).map { id -> DesktopDisplay in
            let bounds = CGDisplayBounds(id)
            let scale = CGDisplayCopyDisplayMode(id).map { bounds.width > 0 ? Double($0.pixelWidth) / bounds.width : 1 } ?? 1
            return DesktopDisplay(id: id, frame: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), scale: scale)
        }
        // The main display first, then the others left to right, so "display 2" does not change between calls.
        return all.sorted { a, b in
            let aMain = CGDisplayIsMain(a.id) != 0, bMain = CGDisplayIsMain(b.id) != 0
            return aMain != bMain ? aMain : a.frame.x < b.frame.x
        }
    }

    package func allWindows() -> [DesktopWindowRef] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let known = Dictionary(uniqueKeysWithValues: runningApps().map { ($0.pid, $0) })
        var frontSeen = false
        var list: [DesktopWindowRef] = []
        for entry in info {
            guard (entry[kCGWindowLayer as String] as? Int) == 0, let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let number = entry[kCGWindowNumber as String] as? UInt32, let app = known[pid],
                  let bounds = entry[kCGWindowBounds as String] as? [String: Double],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"], width >= 50, height >= 50 else { continue }
            var display: CGDirectDisplayID = 0
            var count: UInt32 = 0
            CGGetDisplaysWithPoint(CGPoint(x: x + width / 2, y: y + height / 2), 1, &display, &count)
            // The list runs from the front to the back, so the first window of the front app is the front window.
            let isFront = pid == frontPID && !frontSeen
            if isFront { frontSeen = true }
            list.append(DesktopWindowRef(app: app, title: entry[kCGWindowName as String] as? String ?? "", windowID: number,
                                         frame: DesktopRect(x: x, y: y, width: width, height: height), displayID: display, isFront: isFront))
        }
        return list
    }

    private func menuTitle(_ element: AXUIElement) -> String {
        [AXCaptureSource.string(element, "AXTitle"), AXCaptureSource.string(element, "AXDescription"), AXCaptureSource.string(element, "AXHelp")]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    /// Every window of every app that has a bundle id, on any layer, so a password manager's popover or panel is found too. Used only to
    /// paint over what the privacy rules refuse in a picture of a display.
    package func screenWindows() -> [DesktopWindowRef] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var apps: [pid_t: CaptureApp?] = [:]
        var list: [DesktopWindowRef] = []
        for entry in info {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, let number = entry[kCGWindowNumber as String] as? UInt32,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Double],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"], width > 0, height > 0 else { continue }
            if apps[pid] == nil { apps[pid] = .some(NSRunningApplication(processIdentifier: pid).flatMap(captureApp)) }
            guard let app = apps[pid] ?? nil else { continue }
            var display: CGDirectDisplayID = 0
            var count: UInt32 = 0
            CGGetDisplaysWithPoint(CGPoint(x: x + width / 2, y: y + height / 2), 1, &display, &count)
            list.append(DesktopWindowRef(app: app, title: entry[kCGWindowName as String] as? String ?? "", windowID: number,
                                         frame: DesktopRect(x: x, y: y, width: width, height: height), displayID: display, isFront: false,
                                         layer: entry[kCGWindowLayer as String] as? Int))
        }
        return list
    }

    /// The application element for a read of the menu bar. `AXCaptureSource.appElement` also switches on the page tree of every
    /// Chromium and Electron app it touches, which a look at the menu bar must not do to all of them.
    private func menuBarRoot(_ app: CaptureApp) -> AXUIElement {
        let root = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        return root
    }

    private func statusItems(in root: AXUIElement, of app: CaptureApp) -> [DesktopMenuBarItem] {
        guard let extras = AXCaptureSource.element(root, "AXExtrasMenuBar") else { return [] }
        return AXCaptureSource.elements(extras, "AXChildren").map { DesktopMenuBarItem(app: app, title: menuTitle($0), kind: .status, element: Box($0)) }
    }

    package func statusItems(of app: CaptureApp) -> [DesktopMenuBarItem] {
        guard isTrusted else { return [] }
        return statusItems(in: menuBarRoot(app), of: app)
    }

    /// Seconds the menu bar scan may spend on apps other than the front one.
    private static let menuScanBudget: TimeInterval = 2.5

    /// Status items (AXExtrasMenuBar) of every regular and accessory app, and the menus (AXMenuBar) of the front app. Called on demand
    /// only, because it asks every app. A slow app answers within the messaging timeout or is skipped.
    package func menuBarItems(including front: CaptureApp?) -> [DesktopMenuBarItem] {
        guard isTrusted else { return [] }
        var items: [DesktopMenuBarItem] = []
        // The front app's menus come first, and the scan of the other apps stops after a time budget: each app that does not answer costs
        // its whole messaging timeout, and 26 apps once took 5.9 s before the item was even looked for.
        let started = Date()
        let apps = runningApps().sorted { ($0.pid == front?.pid ? 0 : 1) < ($1.pid == front?.pid ? 0 : 1) }
        for app in apps {
            if app.pid != front?.pid, Date().timeIntervalSince(started) > Self.menuScanBudget { break }
            let root = menuBarRoot(app)
            items += statusItems(in: root, of: app)
            if let front, front.pid == app.pid, let bar = AXCaptureSource.element(root, "AXMenuBar") {
                for child in AXCaptureSource.elements(bar, "AXChildren") {
                    items.append(DesktopMenuBarItem(app: app, title: menuTitle(child), kind: .appMenu, element: Box(child)))
                }
            }
        }
        return items
    }

    /// AXPress on a menu bar item can block while its menu is open, so it runs with a short messaging timeout and a timeout counts as
    /// open. The menu is the item's AXMenu child.
    package func openMenuBarItem(_ item: DesktopMenuBarItem) -> DesktopElement? {
        guard let element = ax(item.element) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.5)
        _ = AXUIElementPerformAction(element, "AXPress" as CFString)
        for _ in 0..<5 {
            Thread.sleep(forTimeInterval: 0.1)
            if let menu = AXCaptureSource.elements(element, "AXChildren").first(where: { AXCaptureSource.string($0, "AXRole") == "AXMenu" }) { return Box(menu) }
        }
        return nil
    }

    package func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect]) -> Data? {
        screenshot(ofDisplay: id, blanking: blanking, longEdge: DesktopImageLimits.claudeStandard.maxLongEdge)
    }

    package func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect], longEdge: Int) -> Data? {
        guard let image = ScreenOCR.screenshot(ofDisplay: id) else { return nil }
        let bounds = CGDisplayBounds(id)
        let scale = bounds.width > 0 ? Double(image.width) / bounds.width : 1
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in blanking {
            // Screen points from the top-left corner of the screen; the bitmap counts up from its bottom-left corner.
            let x = (rect.x - bounds.minX) * scale, top = (rect.y - bounds.minY) * scale
            context.fill(CGRect(x: x, y: Double(image.height) - top - rect.height * scale, width: rect.width * scale, height: rect.height * scale))
        }
        guard let blanked = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: Self.scaled(blanked, longEdge: longEdge)).representation(using: .png, properties: [:])
    }

    package func ax(_ element: DesktopElement) -> AXUIElement? { (element as? Box)?.element }
}

/// The real pointer. Events go to the HID tap, so the window server and the apps see a user's mouse: drag tracking in many apps follows the real
/// pointer and the button state, and ignores events posted to one process. Every event carries `DesktopInputGuard.ownEventMarker`.
package final class LiveSystemPointer: DesktopPointerDriver {
    package static let shared = LiveSystemPointer()

    /// A private state, so the events are the app's alone and do not merge with the user's buttons or keys, and no suppression interval,
    /// so the window server does not hold back the local mouse after an event.
    package static func makeSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        return source
    }

    /// The source of one drag variant: the private one above, or the combined session state with the system's own suppression interval.
    package static func makeSource(_ kind: DesktopDragVariant.Source) -> CGEventSource? {
        switch kind {
        case .privateState: return makeSource()
        case .combinedSession: return CGEventSource(stateID: .combinedSessionState)
        }
    }

    /// The same pointer with the events of the combined session, only for the drag experiment (variants 2, 11 and 12).
    package static let combined = LiveSystemPointer(source: .combinedSession)

    private let source: CGEventSource?

    package init(source kind: DesktopDragVariant.Source = .privateState) { source = Self.makeSource(kind) }

    package func location() -> DesktopPoint? { CGEvent(source: nil).map { DesktopPoint(x: $0.location.x, y: $0.location.y) } }

    /// Builds one mouse event, and posts nothing.
    package static func cgEvent(for event: DesktopMouseEvent, source: CGEventSource?) -> CGEvent? {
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
            return nil
        }
        cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
        if event.phase != .move { cg.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickState)) }
        cg.setIntegerValueField(.mouseEventDeltaX, value: Int64(event.deltaX.rounded()))
        cg.setIntegerValueField(.mouseEventDeltaY, value: Int64(event.deltaY.rounded()))
        cg.setIntegerValueField(.eventSourceUserData, value: event.marker)
        return cg
    }

    /// Builds one scroll event, and posts nothing. Wheel 1 is vertical and positive scrolls up. Wheel 2 is horizontal and positive scrolls left.
    package static func cgEvent(for event: DesktopScrollEvent, source: CGEventSource?) -> CGEvent? {
        let units: CGScrollEventUnit = event.unit == .line ? .line : .pixel
        guard let cg = CGEvent(scrollWheelEvent2Source: source, units: units, wheelCount: 2, wheel1: Int32(event.vertical),
                               wheel2: Int32(event.horizontal), wheel3: 0) else { return nil }
        cg.location = CGPoint(x: event.point.x, y: event.point.y)
        cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
        cg.setIntegerValueField(.eventSourceUserData, value: event.marker)
        return cg
    }

    package func post(_ event: DesktopMouseEvent) -> Bool {
        guard let cg = Self.cgEvent(for: event, source: source) else { return false }
        DesktopOwnInput.shared.beginPointer()
        defer { DesktopOwnInput.shared.endPointer() }
        cg.post(tap: .cghidEventTap)
        return true
    }

    package func scroll(_ event: DesktopScrollEvent) -> Bool {
        guard let cg = Self.cgEvent(for: event, source: source) else { return false }
        DesktopOwnInput.shared.beginPointer()
        defer { DesktopOwnInput.shared.endPointer() }
        cg.post(tap: .cghidEventTap)
        return true
    }

    package func warp(to point: DesktopPoint) {
        DesktopOwnInput.shared.beginPointer()
        defer { DesktopOwnInput.shared.endPointer() }
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: point.y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    package func pause(_ seconds: TimeInterval) { if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } }

    package func display(at point: DesktopPoint) -> DesktopDisplay? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: point.x, y: point.y), 1, &id, &count) == .success, count > 0 else { return nil }
        let bounds = CGDisplayBounds(id)
        let scale = CGDisplayCopyDisplayMode(id).map { bounds.width > 0 ? Double($0.pixelWidth) / bounds.width : 1 } ?? 1
        return DesktopDisplay(id: id, frame: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), scale: scale)
    }
}

/// Key events and typed text for the whole system, through the HID tap from a combined-session source, so the app in front and the
/// system's own shortcuts see what a keyboard makes. Every event carries `DesktopInputGuard.ownEventMarker`, so the input guard does not
/// take it for the user, and the key codes are recorded in `DesktopOwnInput` before they are posted, so ironpet's own hot keys do not
/// take them for the user either.
package final class LiveKeyPoster: DesktopKeyPoster {
    package init() {}
    package static let shared = LiveKeyPoster()

    private let source = CGEventSource(stateID: .combinedSessionState)

    /// Builds one event, and posts nothing. A media key is an `NSSystemDefined` event of subtype 8 whose `data1` holds the NX key code
    /// and the down or up state. The flags are set on every event, so a modifier the user holds does not merge in.
    package static func cgEvent(for event: DesktopKeyEvent, source: CGEventSource?) -> CGEvent? {
        let cg: CGEvent?
        switch event.kind {
        case .media:
            cg = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                    modifierFlags: NSEvent.ModifierFlags(rawValue: DesktopSystemKeys.mediaFlags(down: event.down)),
                                    timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                    data1: DesktopSystemKeys.mediaData1(code: event.keyCode, down: event.down), data2: -1)?.cgEvent
        case .modifier, .key:
            cg = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(event.keyCode), keyDown: event.down)
            if event.kind == .modifier { cg?.type = .flagsChanged }
            cg?.flags = CGEventFlags(rawValue: UInt64(event.flags.rawValue))
        }
        cg?.setIntegerValueField(.eventSourceUserData, value: event.marker)
        return cg
    }

    /// One typed chunk: a down and an up event of key code 0 that carry the characters.
    package static func typedEvents(_ chunk: String, source: CGEventSource?) -> [CGEvent]? {
        let units = Array(chunk.utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return nil }
        for cg in [down, up] {
            cg.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            cg.flags = []
            cg.setIntegerValueField(.eventSourceUserData, value: DesktopInputGuard.ownEventMarker)
        }
        return [down, up]
    }

    package func post(_ events: [DesktopKeyEvent]) -> Bool {
        DesktopOwnInput.shared.recordKeys(events.filter { $0.kind != .media }.map(\.keyCode))
        for event in events {
            guard let cg = Self.cgEvent(for: event, source: source) else { return false }
            cg.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.02)
        }
        // A sequence that switches the front app commits when Cmd goes up, and the app takes the front a moment later. Media presses need no wait.
        let switching: Set<UInt16> = [DesktopSystemKeys.tabCode, DesktopSystemKeys.backtickCode, DesktopSystemKeys.spaceCode]
        if events.contains(where: { $0.kind == .key && $0.down && $0.flags == .maskCommand && switching.contains($0.keyCode) })
            || events.contains(where: { $0.keyCode == DesktopSystemKeys.missionControlCode }) {
            Thread.sleep(forTimeInterval: 0.3)
        }
        return true
    }

    package func type(_ text: String) -> Bool {
        for chunk in DesktopKeySequence.chunks(of: text) {
            guard let events = Self.typedEvents(chunk, source: source) else { return false }
            for cg in events {
                cg.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return true
    }
}

package final class LiveDesktopOpener: DesktopOpener {
    package init() {}
    package func frontmostBrowser() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier.flatMap { CaptureFloor.isBrowser($0) ? $0 : nil }
    }

    package func browser(matching query: String) -> (bundleId: String, name: String)? {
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

    package func frontmostBrowserProcess() -> (bundleId: String, pid: Int32)? {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier, CaptureFloor.isBrowser(id) else { return nil }
        return (id, app.processIdentifier)
    }

    package func processes(ofBundle bundleId: String) -> [Int32] {
        // A background-only process (a headless automation browser) is not a second browser the user could mean.
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { !$0.isTerminated && $0.activationPolicy != .prohibited }.map(\.processIdentifier)
    }

    private static func code(_ text: String) -> OSType { text.utf8.reduce(0) { ($0 << 8) | OSType($1) } }

    private static func specifier(want: String, form: String, data: NSAppleEventDescriptor, container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }

    private static func frontWindow() -> NSAppleEventDescriptor? {
        specifier(want: "cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1), container: .null())
    }

    /// Sends the event to the process id and reports whether the app answered without an error number.
    private static func send(_ event: NSAppleEventDescriptor, what: String = "Apple event") -> Bool {
        do {
            let reply = try event.sendEvent(options: [.waitForReply], timeout: 5)
            let number = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0
            if number != 0 { appleEventLog.notice("\(what) failed, error number \(number)") }
            return number == 0
        } catch {
            appleEventLog.notice("\(what) could not be sent: \((error as NSError).code)")
            return false
        }
    }

    private static let appleEventLog = Log(subsystem: "com.ironpet", category: "desktop-apple-event")

    /// The class codes of a browser's tab. One browser family uses 'CrTb' (its scripting dictionary), others use the standard 'ctab'. They are
    /// tried in turn and the first one that works stops the loop, so a second tab never opens.
    private static let tabClassCodes = ["CrTb", "ctab"]

    /// "every": an absolute ordinal, not an enum.
    private static func every() -> NSAppleEventDescriptor {
        var all = CFSwapInt32HostToBig(code("all "))
        return NSAppleEventDescriptor(descriptorType: DescType(typeAbsoluteOrdinal), bytes: &all, length: MemoryLayout<UInt32>.size) ?? NSAppleEventDescriptor(enumCode: code("all "))
    }

    private static func event(_ id: OSType, pid: Int32) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(withEventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(id),
                                          targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                                          returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private static func isProcess(_ pid: Int32, _ bundleId: String) -> Bool {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { return false }
        return running.bundleIdentifier == bundleId
    }

    /// Sends "set URL of <tab> of window 1 to <address>" straight to the process id, as an Apple event, so the other process of the same
    /// bundle never gets it. A script by application name or bundle id cannot tell two processes apart. The first use asks for Automation access.
    package func navigate(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool {
        guard Self.isProcess(pid, bundleId) else { return false }
        // Some browsers call the front tab "active tab", others "current tab".
        for tabProperty in ["acTa", "cTab"] {
            guard let window = Self.frontWindow(),
                  let tab = Self.specifier(want: "prop", form: "prop", data: NSAppleEventDescriptor(typeCode: Self.code(tabProperty)), container: window),
                  let address = Self.specifier(want: "prop", form: "prop", data: NSAppleEventDescriptor(typeCode: Self.code("URL ")), container: tab) else { continue }
            let event = Self.event(kAESetData, pid: pid)
            event.setParam(address, forKeyword: AEKeyword(keyDirectObject))
            event.setParam(NSAppleEventDescriptor(string: url.absoluteString), forKeyword: AEKeyword(keyAEData))
            if Self.send(event, what: "Set the address (tab property \(tabProperty)) in process \(pid)") { return true }
        }
        return false
    }

    /// Sends "make new tab at end of tabs of window 1 with properties {URL: <address>}" to the process id.
    package func openTab(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool {
        guard Self.isProcess(pid, bundleId) else { return false }
        for tabClass in Self.tabClassCodes {
            guard let window = Self.frontWindow(),
                  let tabs = Self.specifier(want: tabClass, form: "indx", data: Self.every(), container: window) else { continue }
            let event = Self.event(kAECreateElement, pid: pid)
            event.setParam(NSAppleEventDescriptor(typeCode: Self.code(tabClass)), forKeyword: AEKeyword(keyAEObjectClass))
            let place = NSAppleEventDescriptor.record()
            place.setDescriptor(NSAppleEventDescriptor(enumCode: Self.code("end ")), forKeyword: AEKeyword(keyAEPosition))
            place.setDescriptor(tabs, forKeyword: AEKeyword(keyAEObject))
            event.setParam(place.coerce(toDescriptorType: DescType(typeInsertionLoc)) ?? place, forKeyword: AEKeyword(keyAEInsertHere))
            let properties = NSAppleEventDescriptor.record()
            properties.setDescriptor(NSAppleEventDescriptor(string: url.absoluteString), forKeyword: AEKeyword(Self.code("URL ")))
            event.setParam(properties, forKeyword: AEKeyword(keyAEPropData))
            if Self.send(event, what: "Open a tab (class \(tabClass)) in process \(pid)") { return true }
        }
        return false
    }

    /// Like `open -na <browser> --args ...`: a Chromium browser that is already running passes the arguments to the running process, which opens the
    /// address in the profile they name.
    package func open(_ url: URL, inBrowser bundleId: String, arguments: [String]) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.createsNewApplicationInstance = true
        let done = DispatchSemaphore(value: 0)
        var opened = false
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { running, error in
            opened = running != nil && error == nil
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success && opened
    }

    package func open(_ url: URL, inBrowser bundleId: String?) -> Bool {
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
