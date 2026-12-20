import Foundation

/// What `screenPicture()` returns: the picture of one display, how pixels map to points, and what the screen block says about the front
/// window and the pointer.
package struct DesktopScreenShot {
    package var picture: DesktopPicture
    package var map: DesktopPictureMap
    package var frontApp: String?
    /// The bundle id of the front app, for the app note (CHANGE59).
    package var frontBundleId: String?
    package var frontWindow: String
    package var pointer: DesktopScreenBlock.PointerPlace
    /// Lines the screen block adds for the model: a front window hidden because it could not be read, areas hidden by privacy settings.
    package var notes: [String] = []
    /// Helper log lines: the frames dropped and the window that was not read.
    package var log: [String] = []
    /// What was measured about the picture.
    package var frame: DesktopFrameFacts?
    /// The tiles of `picture` as pictures of their own, in order. Empty when the screen is one picture.
    package var tiles: [DesktopPicture] = []
}

/// One element of the front window for the element list, before the loop gives it an id.
package struct DesktopListedElement: Equatable {
    package var ref: String
    package var role: String
    package var label: String
    /// AXHelp as `DesktopScreenElements.shownHelp` leaves it, empty when there is none to show.
    package var help = ""
    package var frame: DesktopRect
    package var secure: Bool
    package var actionable: Bool
}

/// What `element_at` found at a point.
package struct DesktopElementHit: Equatable {
    package var app: String
    package var role: String
    package var label: String
    package var secure: Bool
    /// The ref of the element in the latest read, when it is in one.
    package var ref: String?
    package var frame: DesktopRect?
}

extension DesktopService {
    package static let privateAreaText = "That part of the screen belongs to a window the helper may not read."
    static let screenRecordingOffText = "Screen Recording access is off"
    static let maxListedFrames = 120
    package static let noUsablePictureText = "No usable picture this step: the capture came back empty."
    /// The second read of an unread front window waits this long, in seconds.
    static let frontReadRetryDelay: TimeInterval = 0.3

    /// The picture of the display that holds the front window, as the model sees it. Windows the privacy rules refuse and the password
    /// fields of the front window are painted over. Without Screen Recording access nothing is taken.
    package func screenPicture() async -> Result<DesktopScreenShot, Failure> {
        guard deps.enabled() else { return .failure(Failure(message: "Desktop control is off. Turn it on in ironpet Settings under Screen.")) }
        return await onQueue {
            if let failure = self.ready() { return .failure(failure) }
            guard self.deps.ax.screenRecordingGranted, let feed = self.deps.screenFeed, feed.granted else {
                return .failure(Failure(message: Self.screenRecordingOffText))
            }
            let displays = self.deps.ax.displays()
            guard !displays.isEmpty else { return .failure(Failure(message: "there is no display to take a picture of.")) }
            let front = self.frontWindowForScreen()
            let pointer = self.deps.ax.pointerDriver?.location()
            let index = Self.displayIndex(displays: displays, window: front?.frame, pointer: pointer)
            let display = displays[index]
            // The picture is sized by the image limit of the model that reads it, in tiles when its scale needs them.
            let limit = self.imageLimit
            feed.setPictureLimit(limit, tiles: self.tilesAllowed)
            let plan = DesktopImageLimits.plan(display: display.frame, limit: limit, tiles: self.tilesAllowed)
            let size = (width: plan.width, height: plan.height)
            let map = DesktopPictureMap(display: display.frame, displayNumber: index + 1, displayCount: displays.count, width: size.width, height: size.height, plan: plan)
            // ironpet's own windows (the flame, its label, the cards, a click-through overlay as large as the display) are refused by
            // `windowAllowed`, but the stream is filtered to leave them out (LiveScreenFeed.filter). Painting them over blanked the
            // real screen, up to the whole display, so they are counted and left out of the blanks.
            let onDisplay = self.deps.ax.screenWindows().filter { $0.displayID == display.id }
            let ownWindows = onDisplay.filter { $0.app.bundleId == self.deps.ownBundleId }
            // What each own window is comes from the app (OwnWindowRegistry), by window number. A covering one (the chat window,
            // Settings) is drawn as a grey box, as a person sees it; the ones that take no mouse stay out.
            let split = DesktopOwnWindows.classify(list: ownWindows, registry: self.deps.ownWindows(), ownBundleId: self.deps.ownBundleId)
            // A refused window is painted over only where it shows: its frame minus the windows in front of it, front to back as the
            // list gives them. A window fully covered is not painted and not named.
            let stacked = self.visibleHidden(onDisplay, ownCovering: split.covering.map(\.ref.windowID))
            let hiddenRefs = stacked.map(\.ref)
            let hidden = stacked.flatMap(\.rects)
            var secure: [DesktopRect] = []
            var notes: [String] = []
            var log: [String] = []
            var painted = DesktopFramePainted.no
            var treeRead = true
            var frontPaintedReason = "password field"
            if let front {
                var result = self.read(app: front.app, window: front.window, windows: [])
                if case .failure(let first) = result, !first.refusedByPrivacy {
                    // A busy window (a week view with many rows) can run past the read budget once and answer the next time.
                    self.deps.settle(Self.frontReadRetryDelay)
                    result = self.read(app: front.app, window: front.window, windows: [])
                }
                var scanned: [DesktopRect]?
                if case .failure(let second) = result, !second.refusedByPrivacy {
                    // Still unread. Before painting the window, look for password fields only, then read it once more with more time.
                    // The window's element can be stale by now: ask the app for its windows again and take the same window.
                    let fresh = front.window.windowID.flatMap { id in self.deps.ax.windows(of: front.app).first { $0.windowID == id } } ?? front.window
                    scanned = self.deps.ax.secureFields(in: fresh, budget: self.deps.secureScanBudget)
                    let larger = self.read(app: front.app, window: fresh, windows: [], budget: self.deps.largeBudget)
                    if case .success = larger {
                        result = larger
                        log.append("Front window read past the default budget, read again with a larger one")
                    }
                }
                switch result {
                case .success(let shot):
                    guard let frames = self.secureFrames(in: shot.tree) else {
                        return .failure(Failure(message: "a password field in the front window has no position, so it could not be hidden."))
                    }
                    secure = frames
                    if !frames.isEmpty { painted = .privacy }
                case .failure(let failure):
                    treeRead = false
                    if !failure.refusedByPrivacy, let scanned {
                        // The scan finished: only the password fields it found are painted. A browser window whose address cannot be
                        // read is shown like any other, since the helper no longer needs the address.
                        secure = scanned
                        if !scanned.isEmpty { painted = .privacy }
                        log.append("Front window not read, checked for password fields (\(scanned.count) found), shown: \(failure.message)")
                    } else {
                        // An unread window may hold a password field: paint all of it, or take no picture when its place is unknown.
                        guard let frame = front.frame else { return .failure(Failure(message: "the front window could not be read, so no picture was taken.")) }
                        secure = [frame]
                        painted = failure.refusedByPrivacy ? .privacy : .unread
                        frontPaintedReason = failure.refusedByPrivacy ? "window the privacy rules refuse" : "unread window"
                        if !failure.refusedByPrivacy {
                            notes.append("\(front.app.name)'s window could not be checked for password fields in time, so it is hidden in the picture.")
                            log.append("Front window not read, hidden in the picture: \(failure.message)")
                        }
                    }
                }
            }
            // The page in front may be one the capture rule would refuse: the helper sees it, but its picture is never saved.
            let pageNotStorable = front.map { self.isNotStorable(app: $0.app, title: $0.window.title) } ?? false
            let blanking = DesktopPictureBlanking.rects(windows: hidden, secure: secure, map: map)
            let coveredBoxes: [DesktopCoveredBox] = split.covering.compactMap { window in
                map.pixelRect(of: window.ref.frame).map { DesktopCoveredBox(x: $0.x, y: $0.y, width: $0.width, height: $0.height, name: window.name) }
            }
            let coveredRects = coveredBoxes.map(\.rect)
            feed.setCovered(coveredBoxes)
            for ref in split.unregistered where self.logUnregistered(ref.windowID) { log.append(DesktopOwnWindows.unregisteredLine(ref)) }
            // The picture after an action must be newer than the action. The stream keeps only its newest frame, so right after an
            // action that frame can be from before it: wait for a newer one, then capture one ourselves. Never an old frame as current.
            let stale = self.waitForFreshFrame(feed: feed, display: display.id, log: &log)
            let retake = DesktopFrameRetake(sleep: self.deps.settle)
            let outcome = retake.run(stats: DesktopFrameCheck.Stats(width: size.width, height: size.height), blanked: blanking, onPurpose: painted != .no, covered: coveredRects) { source in
                feed.takeFrame(display: display.id, width: size.width, height: size.height, blanking: blanking, source: stale ? .oneShot : source)
            }
            log.append(contentsOf: outcome.log)
            guard var picture = outcome.picture else {
                if stale { log.append("The screen has not refreshed since the last action") }
                return .failure(Failure(message: stale ? DesktopFrameStamp.notRefreshedText : Self.noUsablePictureText, log: log))
            }
            // The check above is display-wide. A window region that is black inside a frame with content passes it, so the front window's
            // own region is measured too, outside what is painted on purpose.
            let stats = DesktopFrameCheck.Stats(width: size.width, height: size.height)
            let frontPixels = front?.frame.flatMap { map.pixelRect(of: $0) }
            func measure(_ print: DesktopPixelPrint?) -> DesktopFrameBrightness? {
                print.map { DesktopFrameBrightness.measure(print: $0, stats: stats, window: frontPixels, blanked: blanking + coveredRects) }
            }
            let appName = front?.app.name ?? ""
            var origin = outcome.origin
            var brightness = measure(outcome.print)
            if let measured = brightness, measured.regionIsBlack, let front, let frontPixels {
                log.append("The front window's region of the frame is black (mean \(DesktopFrameFacts.level(measured.region?.mean))), taking it again")
                var fixed = false
                // The window itself first, by the path `desktop_screenshot` uses. Only a window whose tree was read: the privacy rules ran on it.
                if treeRead, front.window.windowID != nil, let png = self.deps.ax.screenshot(of: front.window, app: front.app),
                   let shot = feed.composeFrame(display: display.id, width: size.width, height: size.height, blanking: blanking, window: png, at: frontPixels),
                   let print = shot.print, let again = measure(print), !again.regionIsBlack {
                    picture = shot.picture; brightness = again; origin = .window; fixed = true
                }
                if !fixed, let shot = feed.takeFrame(display: display.id, width: size.width, height: size.height, blanking: blanking, source: .oneShot),
                   let print = shot.print, let again = measure(print), !again.regionIsBlack {
                    picture = shot.picture; brightness = again; origin = .oneShotDisplay; fixed = true
                }
                if fixed {
                    log.append("Took the front window's region again from the \(origin.logName)")
                    notes.append("\(appName)'s window is in the picture (mean \(DesktopFrameFacts.level(brightness?.region?.mean))), taken again after the first capture of it came back black.")
                } else {
                    var facts = DesktopFrameFacts(app: appName, origin: origin, brightness: measured, painted: painted, paintedShare: outcome.blankedShare,
                                                  blackAfterAllCaptures: true, treeRead: treeRead)
                    facts.pageNotStorable = pageNotStorable
                    log.append(facts.logLine)
                    return .failure(Failure(message: facts.blackText, log: log, frame: facts))
                }
            }
            var facts = DesktopFrameFacts(app: appName, origin: origin, brightness: brightness, painted: painted, paintedShare: outcome.blankedShare, treeRead: treeRead)
            facts.pageNotStorable = pageNotStorable
            facts.capturedAt = self.deps.now()
            facts.actionEnd = self.actionClock.lastActionEnd
            let blank = { (rect: DesktopRect, reason: String, ref: DesktopWindowRef?) in
                DesktopFrameFacts.Blank(x: rect.x, y: rect.y, width: rect.width, height: rect.height, reason: reason, bundleId: ref?.app.bundleId, layer: ref?.layer)
            }
            var blanks: [DesktopFrameFacts.Blank] = []
            for item in stacked { for rect in item.rects { if let pixels = map.pixelRect(of: rect) { blanks.append(blank(pixels, "window hidden by privacy settings", item.ref)) } } }
            for rect in secure { if let pixels = map.pixelRect(of: rect) { blanks.append(blank(pixels, frontPaintedReason, nil)) } }
            facts.blanks = blanks
            facts.ownWindowsSkipped = ownWindows.count
            facts.dragCheck = self.lastDragCheck
            self.lastDragCheck = nil
            facts.dragDetail = self.lastDragDetail
            self.lastDragDetail = nil
            facts.clickOwner = self.lastClickOwner
            self.lastClickOwner = nil
            facts.covered = coveredBoxes
            facts.coveredShare = outcome.coveredShare
            for box in coveredBoxes { notes.append(DesktopOwnWindows.blockLine(box)) }
            // Every check above ran on the whole picture. The tiles are cut from it last, so a box across the seam is one box and a
            // blanked or covered rect shows in each tile that holds it.
            let pictureFacts = DesktopPictureFacts(display: display.frame, plan: plan)
            facts.picture = pictureFacts
            log.append(pictureFacts.logLine)
            if plan.capped { log.append("The screen needs more than \(DesktopImageLimits.maxTiles) tiles at \(limit.name); sent in \(DesktopImageLimits.maxTiles)") }
            var tiles: [DesktopPicture] = []
            if plan.isTiled {
                guard let cut = feed.cut(picture, into: plan.tiles), cut.count == plan.tiles.count else {
                    return .failure(Failure(message: Self.noUsablePictureText, log: log + ["The picture could not be cut into tiles"], frame: facts))
                }
                tiles = cut
                if let line = pictureFacts.tileLine { notes.append(line) }
            }
            // The frame line stays the last line of the log: the Helper log's row looks for it there.
            log.append(facts.logLine)
            if let line = Self.hiddenByPrivacyLine(hiddenRefs, deps: self.deps) { notes.append(line) }
            var place = DesktopScreenBlock.PointerPlace.unknown
            if let pointer {
                if let pixel = map.pixel(of: pointer) { place = .at(x: pixel.x, y: pixel.y) } else { place = .otherDisplay }
            }
            return .success(DesktopScreenShot(picture: picture, map: map, frontApp: front?.app.name, frontBundleId: front?.app.bundleId,
                                              frontWindow: front.map { self.shownTitle($0.app, $0.window) } ?? "", pointer: place,
                                              notes: notes, log: log, frame: facts, tiles: tiles))
        }
    }

    /// True the first time an unregistered own window number is seen, so the log says it once.
    func logUnregistered(_ number: UInt32) -> Bool {
        unregisteredLock.lock()
        defer { unregisteredLock.unlock() }
        return unregisteredSeen.insert(number).inserted
    }

    /// The process of the window on top at a point, as the system's hit test says. When it answers ironpet (the overlay's accessibility
    /// element, the pet, a card, a covering window that is about to be hidden), ironpet's own windows are looked through: the owner is
    /// the first window of another app at the point in the list's front to back order. Nothing there gives nil.
    func topOwner(at point: DesktopPoint) -> Int32? {
        guard let pid = deps.ax.topWindowOwner(at: point) else { return nil }
        guard deps.ax.runningApps().first(where: { $0.pid == pid })?.bundleId == deps.ownBundleId else { return pid }
        for window in deps.ax.screenWindows() where window.frame.contains(point) {
            if window.app.bundleId == deps.ownBundleId || !DesktopVisibleArea.counts(layer: window.layer) { continue }
            return window.app.pid
        }
        return nil
    }

    /// The refused windows of one display with the rects of each that show, in the list's front to back order. A window counts as in
    /// front when it is in the picture: another app's normal window, and an ironpet window that is drawn as a covered box. ironpet's
    /// pass-through windows and windows on other layers do not count, so an overlay as large as the display never hides a blank.
    func visibleHidden(_ windows: [DesktopWindowRef], ownCovering: [UInt32]) -> [(ref: DesktopWindowRef, rects: [DesktopRect])] {
        var result: [(ref: DesktopWindowRef, rects: [DesktopRect])] = []
        var inFront: [DesktopRect] = []
        for window in windows {
            let own = window.app.bundleId == deps.ownBundleId
            if !own, !windowAllowed(window) {
                let rects = DesktopVisibleArea.visible(of: window.frame, above: inFront)
                if !rects.isEmpty { result.append((window, rects)) }
            }
            // A refused window that shows is painted, so it covers what is behind it like any other.
            let counts = own ? ownCovering.contains(window.windowID) : DesktopVisibleArea.counts(layer: window.layer)
            if counts { inFront.append(window.frame) }
        }
        return result
    }

    /// Whether the stream's newest frame is still from before the last action after waiting up to `DesktopFrameStamp.wait` for a newer one.
    /// True means the take must be a capture of its own.
    private func waitForFreshFrame(feed: DesktopScreenFeed, display: UInt32, log: inout [String]) -> Bool {
        guard let actionEnd = actionClock.lastActionEnd else { return false }
        func fresh() -> Bool { DesktopFrameStamp.isFresh(capturedAt: feed.newestFrameTime(display: display), actionEnd: actionEnd) }
        if fresh() { return false }
        var waited = 0.0
        while waited + 0.000_001 < DesktopFrameStamp.wait {
            deps.settle(DesktopFrameStamp.step)
            waited += DesktopFrameStamp.step
            if fresh() { return false }
        }
        log.append("Screen frame older than the last action, took a capture of its own")
        return true
    }

    /// "Parts of the screen are hidden by your privacy settings: Calendar." The app name is left out for a protected app (a password
    /// manager, the login window), and a private window is named as such.
    static func hiddenByPrivacyLine(_ windows: [DesktopWindowRef], deps: Dependencies) -> String? {
        var names: [String] = []
        for window in windows {
            let name: String
            if deps.privacy.isPrivateWindow(app: window.app, title: window.title) { name = "a private window" }
            else if window.app.bundleId == CaptureFloor.loginWindow || CaptureFloor.deniesApp(window.app.bundleId) { name = "a protected app" }
            else { name = window.app.name }
            if !names.contains(name) { names.append(name) }
        }
        guard !names.isEmpty else { return nil }
        return "Parts of the screen are hidden by your privacy settings: \(names.joined(separator: ", "))."
    }

    /// The display that holds most of the window, else the one with the pointer, else the first.
    static func displayIndex(displays: [DesktopDisplay], window: DesktopRect?, pointer: DesktopPoint?) -> Int {
        if let window {
            var best = -1, area = 0.0
            for (index, display) in displays.enumerated() {
                let width = min(window.x + window.width, display.frame.x + display.frame.width) - max(window.x, display.frame.x)
                let height = min(window.y + window.height, display.frame.y + display.frame.height) - max(window.y, display.frame.y)
                if width > 0, height > 0, width * height > area { best = index; area = width * height }
            }
            if best >= 0 { return best }
        }
        if let pointer, let index = displays.firstIndex(where: {
            pointer.x >= $0.frame.x && pointer.x < $0.frame.x + $0.frame.width && pointer.y >= $0.frame.y && pointer.y < $0.frame.y + $0.frame.height
        }) { return index }
        return 0
    }

    /// A window title the model may see: empty for a private browser window, whose picture is painted over as well.
    private func shownTitle(_ app: CaptureApp, _ window: DesktopWindowInfo) -> String {
        deps.privacy.isPrivateWindow(app: app, title: window.title) ? "" : deps.clean(window.title ?? "")
    }

    private func frontWindowForScreen() -> (app: CaptureApp, window: DesktopWindowInfo, frame: DesktopRect?)? {
        guard let app = targetApp(), checkApp(app) == nil else { return nil }
        let windows = deps.ax.windows(of: app)
        guard let window = windows.first(where: { $0.focused }) ?? windows.first else { return nil }
        return (app, window, deps.ax.frame(of: window.element))
    }

    /// The elements of the front window for the list: the latest read, with frames for the ones the list may show.
    package func screenElements() async -> Result<[DesktopListedElement], Failure> {
        guard deps.enabled() else { return .failure(Failure(message: "Desktop control is off. Turn it on in ironpet Settings under Screen.")) }
        return await onQueue {
            if let failure = self.ready() { return .failure(failure) }
            guard let front = self.frontWindowForScreen() else { return .success([]) }
            switch self.read(app: front.app, window: front.window, windows: []) {
            case .failure(let failure): return .failure(failure)
            case .success(let shot):
                var nodes: [AXNode] = []
                func walk(_ node: AXNode) {
                    if !node.hidden, self.entries[node.ref] != nil { nodes.append(node) }
                    node.children.forEach(walk)
                }
                walk(shot.tree)
                // An image has no list line of its own, unless its help holds a tooltip's text (checked below).
                let wanted = nodes.filter { node in
                    node.isSecure || DesktopTreeText.actionable.contains(node.role) || node.role == "Heading" || node.role == "StaticText" || node.role == "Image"
                }.prefix(Self.maxListedFrames)
                let elements = wanted.compactMap { self.entries[$0.ref]?.element }
                let frames = self.deps.ax.frames(of: elements)
                var out: [DesktopListedElement] = []
                for (node, frame) in zip(wanted, frames) {
                    guard let frame, let element = self.entries[node.ref]?.element else { continue }
                    let text = node.role == "StaticText" || node.role == "Heading"
                    let label = node.isSecure ? "" : (text ? (node.value ?? node.title ?? node.description ?? "") : (node.title ?? node.description ?? node.value ?? ""))
                    let help = node.isSecure ? nil : DesktopScreenElements.shownHelp(self.deps.ax.help(of: element), title: node.title, description: node.description)
                    // An image is listed only for its help.
                    if node.role == "Image", help == nil { continue }
                    out.append(DesktopListedElement(ref: node.ref, role: node.role, label: self.deps.clean(label), help: self.deps.clean(help ?? ""),
                                                    frame: frame, secure: node.isSecure, actionable: !text && node.role != "Image"))
                }
                return .success(out)
            }
        }
    }

    /// What is at a screen point: the app, the element and its ref. A window the privacy rules refuse gives the same answer for every
    /// kind of refusal, and no ref.
    package func elementAt(_ point: DesktopPoint) async -> Result<DesktopElementHit, Failure> {
        guard deps.enabled() else { return .failure(Failure(message: "Desktop control is off. Turn it on in ironpet Settings under Screen.")) }
        return await onQueue {
            if let failure = self.ready() { return .failure(failure) }
            let privateArea = Failure(message: Self.privateAreaText, refusedByPrivacy: true)
            guard let pid = self.topOwner(at: point), let app = self.deps.ax.runningApps().first(where: { $0.pid == pid }) else {
                return .failure(Failure(message: "nothing is at that point."))
            }
            if self.checkApp(app) != nil { return .failure(privateArea) }
            if let covering = self.deps.ax.screenWindows().first(where: {
                $0.app.pid == pid && point.x >= $0.frame.x && point.x <= $0.frame.x + $0.frame.width && point.y >= $0.frame.y && point.y <= $0.frame.y + $0.frame.height
            }), !self.windowAllowed(covering) { return .failure(privateArea) }
            guard let hit = self.deps.ax.element(at: point, in: app), let node = self.deps.ax.attributes(of: hit) else {
                return .failure(Failure(message: "no element is at that point in \(app.name)."))
            }
            let frame = self.deps.ax.frame(of: hit)
            func ref() -> String? {
                self.entries.first(where: { self.deps.ax.sameElement($0.value.element, hit) })?.key
            }
            var found = ref()
            if found == nil, !node.isSecure {
                // The element is not in a read yet: read the window it belongs to once, then look again.
                let windows = self.deps.ax.windows(of: app)
                if let window = windows.first(where: { $0.focused }) ?? windows.first, case .success = self.read(app: app, window: window, windows: []) {
                    found = ref()
                }
            }
            let name = node.isSecure ? "" : self.deps.clean(node.name ?? node.value ?? "")
            return .success(DesktopElementHit(app: app.name, role: node.role, label: name, secure: node.isSecure, ref: node.isSecure ? nil : found, frame: frame))
        }
    }

    /// The front app and window title, for the line that says what a step changed.
    package func frontNames() async -> (app: String, window: String) {
        guard deps.enabled() else { return ("", "") }
        return await onQueue {
            guard let front = self.frontWindowForScreen() else { return ("", "") }
            return (front.app.name, self.shownTitle(front.app, front.window))
        }
    }

    /// The newest grey print of the display the current screen picture is taken from, for the settle wait. Nil without a stream.
    package func screenPrint() async -> DesktopPixelPrint? {
        guard deps.enabled() else { return nil }
        return await onQueue {
            guard self.deps.ax.screenRecordingGranted, let feed = self.deps.screenFeed, feed.granted else { return nil }
            let displays = self.deps.ax.displays()
            guard !displays.isEmpty else { return nil }
            let front = self.frontWindowForScreen()
            let index = Self.displayIndex(displays: displays, window: front?.frame, pointer: self.deps.ax.pointerDriver?.location())
            let id = displays[index].id
            if let actionEnd = self.actionClock.lastActionEnd,
               !DesktopFrameStamp.isFresh(capturedAt: feed.newestFrameTime(display: id), actionEnd: actionEnd) {
                // A print of the old frame cannot say the screen settled: the sample is a capture taken now.
                let size = DesktopPictureMap.pictureSize(display: displays[index].frame, limit: self.imageLimit, tiles: self.tilesAllowed)
                return feed.takeFrame(display: id, width: size.width, height: size.height, blanking: [], source: .oneShot)?.print
            }
            return feed.latestPrint(display: id)
        }
    }

    /// Whether two prints of the display changed over the front window (or `region`, the working region, when one is set), leaving out the
    /// pointer's box and ironpet's own windows. Nil when there is nothing to compare over (CHANGE57).
    package func windowPrintChange(first: DesktopPixelPrint, last: DesktopPixelPrint, region: DesktopRect?) async -> (changed: Bool?, trace: String) {
        await onQueue {
            let displays = self.deps.ax.displays()
            guard !displays.isEmpty else { return (nil, "no displays") }
            let front = self.frontWindowForScreen()
            let pointer = self.deps.ax.pointerDriver?.location()
            let display = displays[Self.displayIndex(displays: displays, window: front?.frame, pointer: pointer)].frame
            guard let area = region ?? front?.frame else { return (nil, "no front window and no working region") }
            let own = self.deps.ax.screenWindows().filter { $0.app.bundleId == self.deps.ownBundleId || CaptureAppKinds.isOwn($0.app.bundleId) }.map(\.frame)
            let answer = DesktopPixelPrint.changed(first, last, inside: area, display: display, pointer: pointer, masked: own)
            let sizes = "prints \(first.width)x\(first.height) and \(last.width)x\(last.height)"
            return (answer, "\(region == nil ? "front window" : "working region") \(Int(area.width))x\(Int(area.height)) of display \(Int(display.width))x\(Int(display.height)), \(own.count) own windows masked, pointer \(pointer == nil ? "unknown" : "known"), \(sizes)")
        }
    }

    /// A closer look at part of the current screen: `rect` in global points, taken at full resolution with the same blanking as the
    /// picture of the whole display.
    package func screenRegion(_ rect: DesktopRect, display number: Int, longEdge: Int) async -> Result<DesktopPicture, Failure> {
        guard deps.enabled() else { return .failure(Failure(message: "Desktop control is off. Turn it on in ironpet Settings under Screen.")) }
        return await onQueue { self.screenRegionNow(rect, display: number, longEdge: longEdge) }
    }

    /// The backing scale of display `number` (1 based): pixels per point. 1 when the display is unknown.
    package func displayScale(_ number: Int) async -> Double {
        await onQueue { self.deps.ax.displays().indices.contains(number - 1) ? self.deps.ax.displays()[number - 1].scale : 1 }
    }

    /// `screenRegion` on the service queue, for work that already runs there.
    func screenRegionNow(_ rect: DesktopRect, display number: Int, longEdge: Int) -> Result<DesktopPicture, Failure> {
        if let failure = self.ready() { return .failure(failure) }
        guard self.deps.ax.screenRecordingGranted, let feed = self.deps.screenFeed, feed.granted else {
            return .failure(Failure(message: Self.screenRecordingOffText))
        }
        let displays = self.deps.ax.displays()
        guard displays.indices.contains(number - 1) else { return .failure(Failure(message: "there is no display \(number).")) }
        let display = displays[number - 1]
        let all = self.deps.ax.screenWindows().filter { $0.displayID == display.id }
        let covering = DesktopOwnWindows.classify(list: all.filter { $0.app.bundleId == self.deps.ownBundleId }, registry: self.deps.ownWindows(), ownBundleId: self.deps.ownBundleId).covering
        let hidden = self.visibleHidden(all, ownCovering: covering.map(\.ref.windowID)).flatMap(\.rects)
        var secure: [DesktopRect] = []
        if let front = self.frontWindowForScreen() {
            switch self.read(app: front.app, window: front.window, windows: []) {
            case .success(let shot):
                guard let frames = self.secureFrames(in: shot.tree) else {
                    return .failure(Failure(message: "a password field in the front window has no position, so it could not be hidden."))
                }
                secure = frames
            case .failure:
                guard let frame = front.frame else { return .failure(Failure(message: "the front window could not be read, so no picture was taken.")) }
                secure = [frame]
            }
        }
        guard let picture = feed.takeRegion(display: display.id, rect: rect, longEdge: longEdge, blanking: hidden + secure) else {
            return .failure(Failure(message: "could not take a closer look."))
        }
        return .success(picture)
    }
}
