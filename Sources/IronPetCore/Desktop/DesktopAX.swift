import Foundation

/// An element the AX layer can act on. The service never looks inside it.
package typealias DesktopElement = AnyObject

package struct DesktopWindowInfo {
    package init(title: String? = nil, windowID: UInt32? = nil, focused: Bool, element: DesktopElement) {
        self.title = title
        self.windowID = windowID
        self.focused = focused
        self.element = element
    }

    package var title: String?
    /// The window server id, so a screenshot is of this window and no other.
    package var windowID: UInt32?
    package var focused: Bool
    package var element: DesktopElement
}

/// A live read of one window. `elements` lists the element behind every node of `root`, in pre-order.
package struct DesktopRead {
    package init(app: CaptureApp, window: DesktopWindowInfo, root: AXNode, elements: [DesktopElement]) {
        self.app = app
        self.window = window
        self.root = root
        self.elements = elements
    }

    package var app: CaptureApp
    package var window: DesktopWindowInfo
    package var root: AXNode
    package var elements: [DesktopElement]
}

/// The live accessibility calls the desktop tools need, behind a protocol so tests can drive the service with a synthetic tree.
package protocol DesktopAX: AnyObject {
    var isTrusted: Bool { get }
    var screenRecordingGranted: Bool { get }
    /// A running app by bundle id or name. An exact match wins over a partial one.
    func runningApp(matching query: String) -> CaptureApp?
    /// The app in front, other than ironpet. Nil when there is none or the adapter cannot tell.
    func frontmostApp() -> CaptureApp?
    /// An ironpet window is in front, so `frontmostApp` is only what was remembered.
    var ownAppInFront: Bool { get }
    func windows(of app: CaptureApp) -> [DesktopWindowInfo]
    func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead?
    /// The frames of the password fields in the window, found by walking it for secure text fields without building the tree. Nil when
    /// the walk did not finish within `budget`, or a field has no position: the window may hold one that was not found.
    func secureFields(in window: DesktopWindowInfo, budget: CaptureReadBudget) -> [DesktopRect]?
    /// The element's own fields, without children. Nil when the element is gone.
    func attributes(of element: DesktopElement) -> AXNode?
    func actions(of element: DesktopElement) -> [String]
    func perform(_ action: String, on element: DesktopElement) -> Bool
    func isSettable(_ attribute: String, on element: DesktopElement) -> Bool
    func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool
    /// The element's AXValue when it is a date, else nil.
    func dateValue(of element: DesktopElement) -> Date?
    /// Sets the element's AXValue to a date. False when the app refused.
    func setDate(_ date: Date, on element: DesktopElement) -> Bool
    /// Focuses the element, or raises it when it is a window.
    func focus(_ element: DesktopElement) -> Bool
    /// A PNG of the window, taken without writing a file. Nil when it cannot be captured.
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data?
    /// The same, scaled to at most `longEdge` pixels on its long edge (the model's image limit).
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp, longEdge: Int) -> Data?
    /// A 32 x 32 grey print of the window, for watching it change. Nil when it cannot be captured.
    func pixelPrint(of window: DesktopWindowInfo, app: CaptureApp) -> DesktopPixelPrint?
    /// The element's children as the app lists them (AXChildren, or AXContents for a popup), live. Empty when it has none or is gone.
    func children(of element: DesktopElement) -> [DesktopElement]
    /// A boolean attribute such as AXSelected, AXDisclosing or AXExpanded. Nil when the element lacks it.
    func boolean(_ attribute: String, of element: DesktopElement) -> Bool?
    /// Where the vertical scroll bar of a scroll area sits, 0 at the top and 1 at the end (AXVerticalScrollBar, then its AXValue). Nil when
    /// the element has no vertical scroll bar or the adapter cannot read it.
    func scrollPosition(of element: DesktopElement) -> Double?
    func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool
    func isFrontmost(_ app: CaptureApp) -> Bool
    /// The real pointer, for drags. Nil when the adapter cannot drive it.
    var pointerDriver: DesktopPointerDriver? { get }
    /// The real pointer with events from another source, for the drag experiment. The default is `pointerDriver`.
    func pointerDriver(source: DesktopDragVariant.Source) -> DesktopPointerDriver?
    /// Every window on every display, front window of the front app flagged. Nothing is filtered: the service applies the privacy rules.
    func allWindows() -> [DesktopWindowRef]
    func displays() -> [DesktopDisplay]
    /// Every window on screen on any layer (panels, popovers), for painting over refused windows in a picture of a display. Defaults to
    /// `allWindows()`.
    func screenWindows() -> [DesktopWindowRef]
    /// The running regular and accessory apps (`DesktopAppFilter`).
    func runningApps() -> [CaptureApp]
    /// The status items of the menu bar, and the menus (File, Edit and so on) of `front`. Read on demand only.
    func menuBarItems(including front: CaptureApp?) -> [DesktopMenuBarItem]
    /// The status items of one app only, so reading a front app that has no window does not ask every other app.
    func statusItems(of app: CaptureApp) -> [DesktopMenuBarItem]
    /// Presses the item and returns its menu. The press may block while the menu is open, so a timeout counts as open. Nil when the
    /// item opened no menu (it may have opened a window instead).
    func openMenuBarItem(_ item: DesktopMenuBarItem) -> DesktopElement?
    /// A PNG of one display, with these screen rectangles painted over. Nil when it cannot be captured.
    func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect]) -> Data?
    /// The same, scaled to at most `longEdge` pixels on its long edge (the model's image limit).
    func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect], longEdge: Int) -> Data?
    /// Brings the app to the front, showing it first when it is hidden.
    func activate(_ app: CaptureApp)
    /// Key events and typed text for the whole system (the HID stream). Every key goes through it, to whatever app is in front. Nil when the adapter cannot.
    var keyPoster: DesktopKeyPoster? { get }
    /// The process that owns the top window at a screen point, found with the system-wide element. Nil when it is not known.
    func topWindowOwner(at point: DesktopPoint) -> Int32?
    /// Reads the output volume, for the answer of a volume key. Nil when the adapter cannot.
    var volumeReader: DesktopVolumeReader? { get }
    /// The running processes with what choosing among several of one app needs.
    func processInfos() -> [DesktopProcessInfo]
    /// Why the last picture of a window or display failed, in a few words, or nil when it is not known.
    var lastScreenshotProblem: String? { get }
    /// The element that has the keyboard focus inside the app.
    func focusedElement(of app: CaptureApp) -> DesktopElement?
    /// The window the element is in (AXWindow), or nil when it is not known.
    func window(containing element: DesktopElement) -> DesktopElement?
    /// Whether two handles name the same element. A live adapter hands out a new handle on every read, so identity is not enough there.
    func sameElement(_ a: DesktopElement?, _ b: DesktopElement?) -> Bool
    /// The element's frame in screen points, or a window's. Nil when it has no position or is gone.
    func frame(of element: DesktopElement) -> DesktopRect?
    /// The frames of several elements at once, nil for one without a position or size.
    func frames(of elements: [DesktopElement]) -> [DesktopRect?]
    /// The element's AXHelp, the text of its tooltip. Nil when it has none.
    func help(of element: DesktopElement) -> String?
    /// The element of the app under a screen point (an accessibility hit test). Nil when there is none.
    func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement?
    /// The whole text of the element, however long. Nil when it has none or cannot be read. A secure field is never read.
    func textContent(of element: DesktopElement) -> String?
    /// The selection or caret in UTF-16 units of `textContent`. Nil when the element does not say.
    func selectedRange(of element: DesktopElement) -> NSRange?
    /// Selects the range, in UTF-16 units. False when the app refused.
    func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool
    /// Whether the element is text that takes edits. Keys on a plain page are shortcuts, so a web area counts only when this is true.
    func isEditableText(_ element: DesktopElement) -> Bool
    /// The selected text of the element (AXSelectedText). Nil when it has none or cannot be read.
    func selectedText(of element: DesktopElement) -> String?
}

/// What pressing a key or typing text did.
package enum DesktopKeyPost: Equatable {
    case posted
    /// The app could not be brought to the front, so nothing was posted: a key goes to whatever is in front.
    case notFront
    /// The poster refused, or the Mac has none.
    case failed
}

extension DesktopAX {
    package func scrollPosition(of element: DesktopElement) -> Double? { nil }
    /// How long a key waits for the app to come to the front.
    package static var frontWait: TimeInterval { 0.5 }

    /// Brings the app to the front and waits up to `frontWait` for it to be there. A key or typed text goes to the app in front, so
    /// this runs before every one. True when the app is in front.
    package func bringToFront(_ app: CaptureApp) -> Bool {
        if isFrontmost(app) { return true }
        activate(app)
        var waited = 0.0
        while waited < Self.frontWait {
            if isFrontmost(app) { return true }
            Thread.sleep(forTimeInterval: 0.05)
            waited += 0.05
        }
        return isFrontmost(app)
    }

    /// Presses a key like a keyboard does: the app first comes to the front, then the key events go to the system.
    package func pressKey(_ stroke: DesktopKeyStroke, in app: CaptureApp) -> DesktopKeyPost {
        guard let poster = keyPoster else { return .failed }
        guard bringToFront(app) else { return .notFront }
        return poster.post(DesktopKeySequence.events(for: stroke)) ? .posted : .failed
    }

    /// Types text into the app's focused element as key events, after the app has come to the front.
    package func typeKeys(_ text: String, in app: CaptureApp) -> DesktopKeyPost {
        guard let poster = keyPoster else { return .failed }
        guard bringToFront(app) else { return .notFront }
        return poster.type(text) ? .posted : .failed
    }

    package func pixelPrint(of window: DesktopWindowInfo, app: CaptureApp) -> DesktopPixelPrint? { nil }
    package func frames(of elements: [DesktopElement]) -> [DesktopRect?] { elements.map { frame(of: $0) } }
    package func help(of element: DesktopElement) -> String? { nil }
    package func textContent(of element: DesktopElement) -> String? { attributes(of: element)?.value }
    package func selectedRange(of element: DesktopElement) -> NSRange? { nil }
    package func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool { false }
    package func isEditableText(_ element: DesktopElement) -> Bool { isSettable("AXValue", on: element) || isSettable("AXSelectedText", on: element) }
    package func selectedText(of element: DesktopElement) -> String? { nil }
    package func window(containing element: DesktopElement) -> DesktopElement? { nil }
    package func dateValue(of element: DesktopElement) -> Date? { nil }
    package func setDate(_ date: Date, on element: DesktopElement) -> Bool { false }
    package func sameElement(_ a: DesktopElement?, _ b: DesktopElement?) -> Bool { a === b }
    package var keyPoster: DesktopKeyPoster? { nil }
    package func topWindowOwner(at point: DesktopPoint) -> Int32? { nil }
    package var volumeReader: DesktopVolumeReader? { nil }
    package var lastScreenshotProblem: String? { nil }
    package func processInfos() -> [DesktopProcessInfo] {
        let front = frontmostApp()
        return runningApps().map { DesktopProcessInfo(pid: $0.pid, frontmost: front?.pid == $0.pid) }
    }
    package func frontmostApp() -> CaptureApp? { nil }
    package var ownAppInFront: Bool { false }
    package var pointerDriver: DesktopPointerDriver? { nil }
    package func pointerDriver(source: DesktopDragVariant.Source) -> DesktopPointerDriver? { pointerDriver }
    package func allWindows() -> [DesktopWindowRef] { [] }
    package func displays() -> [DesktopDisplay] { [] }
    package func screenWindows() -> [DesktopWindowRef] { allWindows() }
    package func runningApps() -> [CaptureApp] { [] }
    package func menuBarItems(including front: CaptureApp?) -> [DesktopMenuBarItem] { [] }
    package func statusItems(of app: CaptureApp) -> [DesktopMenuBarItem] {
        menuBarItems(including: nil).filter { $0.app.pid == app.pid && $0.kind == .status }
    }
    package func openMenuBarItem(_ item: DesktopMenuBarItem) -> DesktopElement? { nil }
    package func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect]) -> Data? { nil }
    package func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect], longEdge: Int) -> Data? { screenshot(ofDisplay: id, blanking: blanking) }
    package func screenshot(of window: DesktopWindowInfo, app: CaptureApp, longEdge: Int) -> Data? { screenshot(of: window, app: app) }
    package func secureFields(in window: DesktopWindowInfo, budget: CaptureReadBudget) -> [DesktopRect]? { nil }
}

/// Nothing is reachable. Test mode uses it, so an automated run never touches the real screen.
package final class IdleDesktopAX: DesktopAX {
    private let granted: Bool

    /// `granted` is for a test that needs a request to get past the permission check and reach the model.
    package init(granted: Bool = false) { self.granted = granted }

    package var isTrusted: Bool { granted }
    package var screenRecordingGranted: Bool { granted }
    package func runningApp(matching query: String) -> CaptureApp? { nil }
    package func windows(of app: CaptureApp) -> [DesktopWindowInfo] { [] }
    package func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? { nil }
    package func attributes(of element: DesktopElement) -> AXNode? { nil }
    package func actions(of element: DesktopElement) -> [String] { [] }
    package func perform(_ action: String, on element: DesktopElement) -> Bool { false }
    package func isSettable(_ attribute: String, on element: DesktopElement) -> Bool { false }
    package func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool { false }
    package func focus(_ element: DesktopElement) -> Bool { false }
    package func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? { nil }
    package func children(of element: DesktopElement) -> [DesktopElement] { [] }
    package func boolean(_ attribute: String, of element: DesktopElement) -> Bool? { nil }
    package func scrollPosition(of element: DesktopElement) -> Double? { nil }
    package func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool { false }
    package func isFrontmost(_ app: CaptureApp) -> Bool { false }
    package func activate(_ app: CaptureApp) {}
    package func focusedElement(of app: CaptureApp) -> DesktopElement? { nil }
    package func frame(of element: DesktopElement) -> DesktopRect? { nil }
    package func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? { nil }
}

/// What opening an address needs from the system, behind a protocol so tests can drive the service without a browser.
package protocol DesktopOpener: AnyObject {
    /// The bundle id of the frontmost app when it is a browser.
    func frontmostBrowser() -> String?
    /// A browser by bundle id or name, running or installed. Nil when none matches.
    func browser(matching query: String) -> (bundleId: String, name: String)?
    /// Opens the address in a new tab of the browser, or of the default browser when `bundleId` is nil.
    func open(_ url: URL, inBrowser bundleId: String?) -> Bool
    /// The frontmost app's bundle id and process id when it is a browser. Two processes can share a bundle id, such as two instances of
    /// a browser with their own profiles, so the process id is what says which one is in front.
    func frontmostBrowserProcess() -> (bundleId: String, pid: Int32)?
    /// The process ids of the running instances of one bundle id.
    func processes(ofBundle bundleId: String) -> [Int32]
    /// Opens the address in a new tab of the front window of the process `pid`, for when two processes share the bundle id and
    /// `open(_:inBrowser:)` could pick the wrong one. False when it did not reach exactly that process.
    func openTab(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool
    /// Loads the address in the front tab of the front window of the process `pid`, without opening a tab. False when the address did
    /// not reach exactly that process (it cannot be addressed by pid, the browser refused, or it has no window).
    func navigate(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool
    /// Starts the browser (or asks the running one) with the address and these command line arguments, such as `--profile-directory=Profile 1`.
    func open(_ url: URL, inBrowser bundleId: String, arguments: [String]) -> Bool
}

extension DesktopOpener {
    package func open(_ url: URL, inBrowser bundleId: String, arguments: [String]) -> Bool { false }
}

package final class IdleDesktopOpener: DesktopOpener {
    package init() {}

    package func frontmostBrowser() -> String? { nil }
    package func browser(matching query: String) -> (bundleId: String, name: String)? { nil }
    package func open(_ url: URL, inBrowser bundleId: String?) -> Bool { false }
    package func frontmostBrowserProcess() -> (bundleId: String, pid: Int32)? { nil }
    package func processes(ofBundle bundleId: String) -> [Int32] { [] }
    package func navigate(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool { false }
    package func openTab(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool { false }
}

extension DesktopScreenFeed {
    package func composeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], window png: Data, at window: DesktopRect) -> DesktopFrameShot? { nil }
    package func newestFrameTime(display: UInt32) -> Date? { nil }
    package func takeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], source: DesktopFrameSource) -> DesktopFrameShot? {
        take(display: display, width: width, height: height, blanking: blanking).map { DesktopFrameShot(picture: $0) }
    }
}

/// The live pictures of a display for the model: one stream that runs while a task runs, with a one-shot capture as the fallback. The
/// Mac one is `LiveScreenFeed`.
package protocol DesktopScreenFeed: AnyObject {
    /// Screen Recording access is on.
    var granted: Bool { get }
    /// A JPEG of `display` at `width` x `height` pixels with the pointer, and `blanking` (pixel rects of that picture) painted black. Nil
    /// when no picture could be taken.
    func take(display: UInt32, width: Int, height: Int, blanking: [DesktopRect]) -> DesktopPicture?
    /// The same picture with the grey print of the frame as it was painted, taken from the stream (`.stream`) or by a one-shot capture of
    /// the display (`.oneShot`). Nil when that path has no complete frame. A feed that cannot make a print returns none, and the frame
    /// is then trusted.
    func takeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], source: DesktopFrameSource) -> DesktopFrameShot?
    /// A frame of `display` (a one-shot capture) with the PNG picture of one window drawn into `window` (a pixel rect of the picture)
    /// before `blanking` is painted. Nil when the feed cannot do it.
    func composeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], window png: Data, at window: DesktopRect) -> DesktopFrameShot?
    /// A JPEG of `rect` (global points) of `display` at its full resolution, at most `longEdge` pixels on its long edge, with `blanking`
    /// (global points) painted black. Nil when no picture could be taken.
    func takeRegion(display: UInt32, rect: DesktopRect, longEdge: Int, blanking: [DesktopRect]) -> DesktopPicture?
    /// The pixels of `rect` (global points) of `display` as they are now, at the display's own resolution, by a one-shot capture. Nil when
    /// no capture could be taken. A feed that cannot do it returns nil, and the drag check then says it cannot tell.
    func takeCrop(display: UInt32, rect: DesktopRect) -> DesktopCrop?
    /// The newest grey print of the display, for the settle wait. Nil when there is no frame yet.
    func latestPrint(display: UInt32) -> DesktopPixelPrint?
    /// When the newest stream frame of the display was captured. Nil when there is none, or when the feed cannot say: such a frame is
    /// trusted, as a frame with no print is.
    func newestFrameTime(display: UInt32) -> Date?
    /// A task starts or ends: the stream starts or stops.
    func taskStarted()
    func taskEnded()
    /// The ironpet windows that cover part of the display, as boxes in picture pixels, painted into the pictures this feed takes from now
    /// on (a mid-grey box with the window's name). An empty list clears them.
    func setCovered(_ boxes: [DesktopCoveredBox])
    /// The image limit the stream is sized for. The stream's own size follows it; a picture is always drawn at the size it is asked for.
    func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool)
    /// The tiles of one whole picture as pictures of their own: crops of its pixels. Nil when the feed cannot cut.
    func cut(_ picture: DesktopPicture, into tiles: [DesktopPictureTile]) -> [DesktopPicture]?
}

extension DesktopScreenFeed {
    package func setCovered(_ boxes: [DesktopCoveredBox]) {}
    package func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) {}
    package func cut(_ picture: DesktopPicture, into tiles: [DesktopPictureTile]) -> [DesktopPicture]? { nil }
    package func takeCrop(display: UInt32, rect: DesktopRect) -> DesktopCrop? { nil }
}
