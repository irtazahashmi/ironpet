import Foundation

/// The `capture` tool: a picture of one element, a region or a window, put on the clipboard or kept in a temporary file. It posts no key,
/// press or mouse event, and it sends nothing. Every privacy rule of reading a window applies before a picture is taken.
extension DesktopService {
    /// The most windows a region of a display may overlap before it is refused. Each is read for password fields.
    static let maxCaptureWindows = 4

    /// What a capture is about to take: the plan, and where it is taken from.
    struct CaptureAim {
        enum Source { case window(id: UInt32, pid: Int32), display(id: UInt32) }
        var source: Source
        var plan: DesktopCapturePlan
        var appName: String
        var windowTitle: String
        var what: String
        var label: String
    }

    package func capture(_ request: DesktopCaptureRequest) async -> Result<DesktopCaptured, DesktopCaptureFailure> {
        guard deps.enabled() else { return .failure(DesktopCaptureFailure("Desktop control is off. The user turns it on in ironpet Settings under Screen.")) }
        // Paused or locked ends it before anything else, including a switch of the front app.
        if let failure = blockedFailure() { return .failure(failure) }
        checkHover()
        if let failure = frontAfterSwitchFailure() { return .failure(DesktopCaptureFailure(failure.message, refused: true)) }
        if let seconds = request.seconds { return await record(request, seconds: seconds) }
        return await onQueue { self.takeCapture(request) }
    }

    /// Puts the clipboard back as it was before the first capture of the request, unless something else wrote to it since.
    package func restoreClipboard() { deps.clipboard.restoreIfUnchanged() }

    func blockedFailure() -> DesktopCaptureFailure? {
        guard deps.privacy.isBlocked(now: deps.now()) else { return nil }
        let reason = deps.privacy.checkApp(CaptureApp(bundleId: "", name: "", pid: 0), now: deps.now()) == .locked
            ? "The screen is locked, so nothing was captured." : "Capture is paused, so nothing was captured."
        return DesktopCaptureFailure(reason, refused: true)
    }

    private func takeCapture(_ request: DesktopCaptureRequest) -> Result<DesktopCaptured, DesktopCaptureFailure> {
        func record(_ outcome: DesktopActionRecord.Outcome, app: String = "", window: String = "", note: String) {
            emit(DesktopActionRecord(at: deps.now(), app: app, window: window, role: "", name: "", action: "capture", outcome: outcome, note: note))
        }
        if let failure = ready() { return .failure(DesktopCaptureFailure(failure.message)) }
        // Paused or locked ends it before any app is looked at: a region of a display has no single app to check.
        if let failure = blockedFailure() {
            record(.refused, note: failure.message)
            return .failure(failure)
        }
        let aim: CaptureAim
        switch resolve(request) {
        case .failure(let failure):
            record(failure.refused ? .refused : .failed, note: failure.message)
            return .failure(failure)
        case .success(let found): aim = found
        }
        guard deps.ax.screenRecordingGranted else {
            return .failure(DesktopCaptureFailure("ironpet has no Screen Recording access. The user allows it in System Settings > Privacy & Security > Screen Recording."))
        }
        let image: DesktopCapturedImage?
        switch aim.source {
        case .window(let id, let pid): image = deps.capturer.captureWindow(id: id, pid: pid, plan: aim.plan)
        case .display(let id): image = deps.capturer.captureDisplay(id: id, plan: aim.plan)
        }
        guard let image else {
            let message = pictureFailure()
            record(.failed, app: aim.appName, window: aim.windowTitle, note: message)
            return .failure(DesktopCaptureFailure(message))
        }
        let path: URL
        do { path = try deps.captureFiles.write(image.png, label: aim.label, at: deps.now()) } catch {
            record(.failed, app: aim.appName, window: aim.windowTitle, note: "could not write the temporary file")
            return .failure(DesktopCaptureFailure("could not write the picture to a temporary file."))
        }
        var onClipboard = false
        if request.destination == .clipboard {
            guard deps.clipboard.put(png: image.png) else {
                record(.failed, app: aim.appName, window: aim.windowTitle, note: "the clipboard did not take the picture")
                return .failure(DesktopCaptureFailure("the picture could not be put on the clipboard. It is saved at \(path.path)."))
            }
            onClipboard = true
        }
        record(.done, app: aim.appName, window: aim.windowTitle, note: "\(image.pixelWidth)x\(image.pixelHeight), \(onClipboard ? "clipboard and file" : "file")")
        return .success(DesktopCaptured(image: image, path: path.path, onClipboard: onClipboard, source: aim.what, label: aim.label))
    }

    // MARK: Aiming

    func resolve(_ request: DesktopCaptureRequest) -> Result<CaptureAim, DesktopCaptureFailure> {
        let label = request.label.trimmingCharacters(in: .whitespacesAndNewlines)
        switch request.target {
        case .front(let app):
            switch capture(app: app, window: nil) {
            case .failure(let failure): return .failure(Self.captureFailure(failure))
            case .success(let shot): return wholeWindow(shot, label: label.isEmpty ? "window" : label)
            }
        case .window(let listing):
            guard let app = deps.ax.runningApps().first(where: { $0.pid == listing.pid }) else {
                return .failure(DesktopCaptureFailure("that window's app is no longer running."))
            }
            if let failure = checkApp(app) { return .failure(Self.captureFailure(failure)) }
            guard let chosen = deps.ax.windows(of: app).first(where: { $0.windowID == listing.windowID }) else {
                return .failure(DesktopCaptureFailure("that window is gone. List the windows again."))
            }
            switch read(app: app, window: chosen, windows: []) {
            case .failure(let failure): return .failure(Self.captureFailure(failure))
            case .success(let shot): return wholeWindow(shot, label: label.isEmpty ? "window" : label)
            }
        case .element(let ref):
            return element(ref, label: label.isEmpty ? "element" : label)
        case .region(let pixels, let map, let app, let window):
            guard let app else { return displayRegion(pixels, map: map, label: label.isEmpty ? "region" : label) }
            switch capture(app: app, window: window) {
            case .failure(let failure): return .failure(Self.captureFailure(failure))
            case .success(let shot):
                guard let frame = deps.ax.frame(of: shot.window.element) else { return .failure(DesktopCaptureFailure(pictureFailure())) }
                guard Self.sameFrame(frame, map.window) else {
                    return .failure(DesktopCaptureFailure("the window moved or changed size since the screenshot. Take a new screenshot, then capture again."))
                }
                guard let crop = DesktopCaptureGeometry.crop(pixels: pixels, map: map), let cut = DesktopCaptureGeometry.intersection(crop, frame) else {
                    return .failure(DesktopCaptureFailure("that region is empty, smaller than 4 by 4 pixels, or outside the screenshot."))
                }
                return aimAtWindow(shot, frame: frame, crop: cut, label: label.isEmpty ? "region" : label)
            }
        }
    }

    private func wholeWindow(_ shot: Snapshot, label: String) -> Result<CaptureAim, DesktopCaptureFailure> {
        guard let frame = deps.ax.frame(of: shot.window.element) else { return .failure(DesktopCaptureFailure(pictureFailure())) }
        return aimAtWindow(shot, frame: frame, crop: frame, label: label)
    }

    private func element(_ ref: String, label: String) -> Result<CaptureAim, DesktopCaptureFailure> {
        guard let known = lookup(ref) else {
            return .failure(DesktopCaptureFailure("ref \(ref) is not known or its element changed. Read the window again and use an id from it."))
        }
        if let failure = checkApp(known.app) { return .failure(Self.captureFailure(failure)) }
        // A read of the whole window comes first, so private windows and denied addresses apply, and so the password fields are known.
        switch read(app: known.app, window: known.window, windows: []) {
        case .failure(let failure): return .failure(Self.captureFailure(failure))
        case .success(let shot):
            guard let entry = lookup(ref), entry.key == known.key, let live = deps.ax.attributes(of: entry.element) else {
                return .failure(DesktopCaptureFailure("ref \(ref) is not known or its element changed. Read the window again and use an id from it."))
            }
            if live.isSecure || entry.role == "SecureTextField" { return .failure(DesktopCaptureFailure("ironpet never captures a password field.", refused: true)) }
            guard let windowFrame = deps.ax.frame(of: entry.window.element), let frame = deps.ax.frame(of: entry.element) else {
                return .failure(DesktopCaptureFailure("that element has no position on screen, so it cannot be captured."))
            }
            guard let crop = DesktopCaptureGeometry.crop(element: frame, in: windowFrame) else {
                return .failure(DesktopCaptureFailure("that element is empty, smaller than 4 by 4 points, or not visible in its window."))
            }
            return aimAtWindow(shot, frame: windowFrame, crop: crop, label: label)
        }
    }

    /// A picture of the window, cut to `crop`, with the password fields of its tree painted over.
    private func aimAtWindow(_ shot: Snapshot, frame: DesktopRect, crop: DesktopRect, label: String) -> Result<CaptureAim, DesktopCaptureFailure> {
        guard let id = shot.window.windowID else { return .failure(DesktopCaptureFailure(pictureFailure())) }
        guard let secure = secureFrames(in: shot.tree) else {
            return .failure(DesktopCaptureFailure("a password field in that window has no position, so it could not be hidden. Capture a smaller part of another window.", refused: true))
        }
        let title = deps.clean(shot.window.title ?? "")
        let plan = DesktopCapturePlan(frame: frame, crop: crop, blanking: DesktopCaptureGeometry.blanking(secure: secure, in: crop))
        return .success(CaptureAim(source: .window(id: id, pid: shot.app.pid), plan: plan, appName: shot.app.name, windowTitle: title,
                                   what: shot.app.name + (title.isEmpty ? "" : ", window \"\(title)\""), label: label))
    }

    /// The frames of the password fields in a read tree, or nil when one of them has no frame to paint over.
    func secureFrames(in tree: AXNode) -> [DesktopRect]? {
        var frames: [DesktopRect] = []
        var missing = false
        func walk(_ node: AXNode) {
            if node.isSecure {
                if let entry = entries[node.ref], let frame = deps.ax.frame(of: entry.element) { frames.append(frame) } else { missing = true }
            }
            node.children.forEach(walk)
        }
        walk(tree)
        return missing ? nil : frames
    }

    private func displayRegion(_ pixels: DesktopRect, map: DesktopShotMap, label: String) -> Result<CaptureAim, DesktopCaptureFailure> {
        guard let display = deps.ax.displays().first(where: { Self.sameFrame($0.frame, map.window) }) else {
            return .failure(DesktopCaptureFailure("the display of the last picture changed. Take a new screenshot of the display, then capture again."))
        }
        guard let region = DesktopCaptureGeometry.crop(pixels: pixels, map: map), let crop = DesktopCaptureGeometry.intersection(region, display.frame) else {
            return .failure(DesktopCaptureFailure("that region is empty, smaller than 4 by 4 pixels, or outside the screenshot."))
        }
        let own = deps.ownBundleId
        // ironpet's own windows (the pill, the marker, a drawing) are left out of the picture itself, so they are not asked about here.
        let over = deps.ax.screenWindows().filter {
            $0.displayID == display.id && $0.app.bundleId != own && DesktopCaptureGeometry.intersection($0.frame, crop) != nil
        }
        for ref in over where !windowAllowed(ref) { return .failure(DesktopCaptureFailure(refusal(for: ref), refused: true)) }
        var secure: [DesktopRect] = []
        var readable = 0
        for ref in over {
            guard let window = deps.ax.windows(of: ref.app).first(where: { $0.windowID == ref.windowID }) else { continue }
            readable += 1
            if readable > Self.maxCaptureWindows {
                return .failure(DesktopCaptureFailure("too many windows in that area, capture a window or an element instead.", refused: true))
            }
            switch read(app: ref.app, window: window, windows: []) {
            case .failure(let failure):
                let why = Self.captureFailure(failure)
                // A window that cannot be read may hold a password field, so the picture is not taken.
                return .failure(DesktopCaptureFailure(why.refused ? why.message : "a window in that area could not be checked for password fields. Capture a window or an element instead.", refused: true))
            case .success(let shot):
                guard let frames = secureFrames(in: shot.tree) else {
                    return .failure(DesktopCaptureFailure("a password field in that area has no position, so it could not be hidden.", refused: true))
                }
                secure += frames
            }
        }
        let plan = DesktopCapturePlan(frame: display.frame, crop: crop, blanking: DesktopCaptureGeometry.blanking(secure: secure, in: crop))
        return .success(CaptureAim(source: .display(id: display.id), plan: plan, appName: "", windowTitle: "", what: "a region of the screen", label: label))
    }

    /// Why a window in the region keeps the picture from being taken, by kind. It never names an excluded app.
    func refusal(for ref: DesktopWindowRef) -> String {
        if ref.app.bundleId == CaptureFloor.loginWindow { return "the login window is in that area, so nothing was captured." }
        if CaptureFloor.deniesApp(ref.app.bundleId) { return "a password manager or protected system window is in that area, so nothing was captured." }
        if checkApp(ref.app) != nil { return "a window of an app that is excluded from capture is in that area, so nothing was captured." }
        return "a private browser window is in that area, so nothing was captured."
    }

    static func sameFrame(_ a: DesktopRect, _ b: DesktopRect) -> Bool {
        abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    /// A failure of a read or an app check. The ones that say ironpet does not read or act are the privacy rules.
    private static func captureFailure(_ failure: Failure) -> DesktopCaptureFailure {
        DesktopCaptureFailure(failure.message, refused: failure.refusedByPrivacy || failure.message.hasPrefix("ironpet does not") || DesktopLiveWindowCheck.isRefusal(failure.message))
    }
}
