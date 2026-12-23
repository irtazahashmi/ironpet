import Foundation

/// The map between the pixels of the picture the model sees and the points of the screen. A display frame is in global points with the
/// top-left origin of the main display (what `CGDisplayBounds` and the accessibility API give). The map uses only that frame and the
/// picture's own width and height, so a Retina and a non-Retina display behave the same: the backing scale changes the capture, never
/// the mapping.
package struct DesktopPictureMap: Equatable {
    package var display: DesktopRect
    /// 1 based, in the order of `DesktopAX.displays()`.
    package var displayNumber: Int
    package var displayCount: Int
    /// The whole picture's width and height. In tiles mode the tiles are crops of this one picture, so pixels always mean its pixels.
    package var width: Int
    package var height: Int
    /// How the picture was made (its table entry and tiles). Nil for a map built without one.
    package var plan: DesktopPicturePlan?

    package init(display: DesktopRect, displayNumber: Int = 1, displayCount: Int = 1, width: Int, height: Int, plan: DesktopPicturePlan? = nil) {
        self.display = display
        self.displayNumber = displayNumber
        self.displayCount = displayCount
        self.width = width
        self.height = height
        self.plan = plan
    }

    /// The screen point of a pixel, or nil outside the picture.
    package func point(x: Double, y: Double) -> DesktopPoint? {
        guard x >= 0, y >= 0, x <= Double(width), y <= Double(height), width > 0, height > 0 else { return nil }
        return DesktopPoint(x: display.x + x * display.width / Double(width), y: display.y + y * display.height / Double(height))
    }

    /// The pixel of a screen point, or nil when the point is not on this display.
    package func pixel(of point: DesktopPoint) -> (x: Int, y: Int)? {
        guard display.width > 0, display.height > 0 else { return nil }
        let x = (point.x - display.x) * Double(width) / display.width
        let y = (point.y - display.y) * Double(height) / display.height
        guard x >= 0, y >= 0, x <= Double(width), y <= Double(height) else { return nil }
        return (Int(x.rounded()), Int(y.rounded()))
    }

    /// A screen rect as a pixel rect, rounded outward and clipped to the picture. Nil when nothing of it is on the picture.
    package func pixelRect(of rect: DesktopRect) -> DesktopRect? {
        guard display.width > 0, display.height > 0, rect.width > 0, rect.height > 0 else { return nil }
        let sx = Double(width) / display.width, sy = Double(height) / display.height
        let left = max(0, ((rect.x - display.x) * sx).rounded(.down)), top = max(0, ((rect.y - display.y) * sy).rounded(.down))
        let right = min(Double(width), ((rect.x + rect.width - display.x) * sx).rounded(.up))
        let bottom = min(Double(height), ((rect.y + rect.height - display.y) * sy).rounded(.up))
        guard right > left, bottom > top else { return nil }
        return DesktopRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The text of the error for a pixel outside the picture.
    package var outsideText: String { "that pixel is outside the picture, which is \(width) by \(height) pixels." }
}

/// The parts of a picture that are painted black before it leaves: windows the privacy rules refuse and the password fields of the front
/// window, as pixel rects of the picture.
package enum DesktopPictureBlanking {
    package static func rects(windows: [DesktopRect], secure: [DesktopRect], map: DesktopPictureMap) -> [DesktopRect] {
        (windows + secure).compactMap { map.pixelRect(of: $0) }
    }
}

/// One element the list may show.
package struct DesktopScreenElement: Equatable {
    package var id: Int
    /// With or without the AX prefix, any case.
    package var role: String
    package var label: String
    /// The element's AXHelp, where a tooltip's text lives. Empty when it has none or it only repeats the title or the description.
    package var help = ""
    /// The frame in screen points.
    package var frame: DesktopRect
    package var secure: Bool
    /// A control the model can press, focus or type into. False for static text and headings.
    package var actionable: Bool

    package init(id: Int, role: String, label: String, frame: DesktopRect, secure: Bool = false, actionable: Bool = true) {
        self.id = id
        self.role = role
        self.label = label
        self.frame = frame
        self.secure = secure
        self.actionable = actionable
    }
}

/// The element list of the screen block: at most 40 lines of `[id] role "label" x,y` in picture pixels, in reading order.
package enum DesktopScreenElements {
    package static let maxLines = 40
    package static let maxLabel = 40
    package static let maxStatic = 10
    package static let maxHelp = 80
    package static let maxBytes = 2_000
    /// Centres this close in y count as one row.
    static let rowTolerance = 8.0

    package static func list(items: [DesktopScreenElement], map: DesktopPictureMap, blanked: [DesktopRect],
                             maxLines: Int = DesktopScreenElements.maxLines, maxLabel: Int = DesktopScreenElements.maxLabel) -> [String] {
        struct Placed { var item: DesktopScreenElement; var x: Int; var y: Int }
        var placed: [Placed] = []
        for item in items {
            let centre = DesktopPoint(x: item.frame.x + item.frame.width / 2, y: item.frame.y + item.frame.height / 2)
            guard let pixel = map.pixel(of: centre) else { continue }
            let at = DesktopPoint(x: Double(pixel.x), y: Double(pixel.y))
            if blanked.contains(where: { at.x >= $0.x && at.x <= $0.x + $0.width && at.y >= $0.y && at.y <= $0.y + $0.height }) { continue }
            if !item.secure, !item.actionable, item.label.trimmingCharacters(in: .whitespaces).isEmpty, item.help.isEmpty { continue }
            placed.append(Placed(item: item, x: pixel.x, y: pixel.y))
        }
        // Actionable elements win over static texts, and at most `maxStatic` texts are kept.
        var chosen = placed.filter { $0.item.actionable || $0.item.secure }
        let statics = placed.filter { !$0.item.actionable && !$0.item.secure }
        let room = max(0, maxLines - chosen.count)
        var droppedStatics = max(0, statics.count - maxStatic)
        let keepStatics = statics.prefix(min(maxStatic, room))
        droppedStatics += max(0, min(maxStatic, statics.count) - keepStatics.count)
        chosen = chosen.sorted { reading($0.y, $0.x, $1.y, $1.x) }
        var dropped = droppedStatics
        if chosen.count > maxLines {
            dropped += chosen.count - maxLines
            chosen = Array(chosen.prefix(maxLines))
        }
        var all = (chosen + keepStatics).sorted { reading($0.y, $0.x, $1.y, $1.x) }
        func line(_ placed: Placed) -> String {
            if placed.item.secure { return "[\(placed.item.id)] textfield (password)" }
            let help = placed.item.help.isEmpty ? "" : " help \"\(placed.item.help.prefix(maxHelp))\""
            return "[\(placed.item.id)] \(role(placed.item.role)) \"\(label(placed.item.label, max: maxLabel))\"\(help) \(placed.x),\(placed.y)"
        }
        var lines = all.map(line)
        func bytes(_ lines: [String], _ more: Int) -> Int {
            lines.reduce(0) { $0 + $1.utf8.count + 1 } + (more > 0 ? moreLine(more).utf8.count + 1 : 0)
        }
        while bytes(lines, dropped) > maxBytes, !all.isEmpty {
            // The statics go first, then the last actionable lines.
            if let index = all.lastIndex(where: { !$0.item.actionable && !$0.item.secure }) {
                all.remove(at: index)
                lines.remove(at: index)
            } else {
                all.removeLast()
                lines.removeLast()
            }
            dropped += 1
        }
        if dropped > 0 { lines.append(moreLine(dropped)) }
        return lines
    }

    static func moreLine(_ count: Int) -> String { "(\(count) more: read_window lists them all)" }

    /// Top to bottom, then left to right, with centres within `rowTolerance` of each other in one row.
    private static func reading(_ ay: Int, _ ax: Int, _ by: Int, _ bx: Int) -> Bool {
        if abs(Double(ay - by)) <= rowTolerance { return ax < bx || (ax == bx && ay < by) }
        return ay < by
    }

    static func role(_ raw: String) -> String {
        (raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw).lowercased()
    }

    /// The help text to show: one line, no double quotes, cut at 80 characters. Nil when it is empty or only repeats the title or the description.
    package static func shownHelp(_ help: String?, title: String?, description: String?) -> String? {
        guard let help else { return nil }
        let flat = help.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return nil }
        for other in [title, description] {
            if let other, other.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(flat) == .orderedSame { return nil }
        }
        return String(flat.prefix(maxHelp))
    }

    static func label(_ text: String, max: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'").trimmingCharacters(in: .whitespaces)
        guard flat.count > max else { return flat }
        return String(flat.prefix(max - 1)) + "…"
    }
}

extension DesktopScreenBlock {
    /// How the settle ended, for the first line of the screen text.
    package enum Settle: Equatable {
        /// The first request of a task: no actions came before it.
        case first
        case settled(after: TimeInterval)
        case stillChanging(after: TimeInterval)
    }

    /// The pointer relative to the picture's display.
    package enum PointerPlace: Equatable {
        case at(x: Int, y: Int)
        case otherDisplay
        case unknown
    }

    /// The text that opens the screen block, word for word as the model reads it.
    package static func text(map: DesktopPictureMap?, front: (app: String, window: String)?, pointer: PointerPlace, settle: Settle,
                             elements: [String], failure: String?, listOn: Bool, pictureMissing: Bool,
                             missingReason: String = "No picture: Screen Recording access is off. Work from the elements, read_window and element_at.",
                             notes: [String] = []) -> String {
        func seconds(_ value: TimeInterval) -> String { String(format: "%.1f", value) }
        var head: String
        switch settle {
        case .first: head = "Current screen."
        case .settled(let after): head = "Current screen after your last actions (settled after \(seconds(after)) s)."
        case .stillChanging(let after): head = "Current screen after your last actions (still changing after \(seconds(after)) s)."
        }
        var lines: [String] = []
        if let map, !pictureMissing {
            head += " Picture of display \(map.displayNumber) of \(map.displayCount), \(map.width)x\(map.height) pixels. click_at, hover and drag take pixels of this picture."
            lines.append(head)
        } else {
            lines.append(head)
            lines.append(missingReason)
        }
        var frontLine = "Front: "
        if let front {
            frontLine += front.window.isEmpty ? "\(front.app)." : "\(front.app), window \"\(front.window)\"."
        } else {
            frontLine += "none."
        }
        switch pointer {
        case .at(let x, let y): frontLine += " Pointer at \(x),\(y)."
        case .otherDisplay: frontLine += " Pointer is on another display."
        case .unknown: break
        }
        lines.append(frontLine)
        lines.append(contentsOf: notes)
        if let failure {
            lines.append(failure)
        } else if !listOn {
            lines.append("Element list off. read_window lists the elements and element_at names what is at a pixel.")
        } else {
            lines.append("Elements in the front window (id, role, label, centre in pixels):")
            lines.append(contentsOf: elements)
        }
        return lines.joined(separator: "\n")
    }
}

/// When the screen stream runs. It runs only while a task runs, and a take for another display changes its filter. After two stream
/// errors within 60 seconds the policy asks for one-shot captures until the mode turns off.
package struct DesktopScreenFeedPolicy: Equatable {
    package enum Action: Equatable {
        case none
        case start(display: UInt32?)
        case stop
        case changeDisplay(UInt32)
    }

    package enum Take: Equatable {
        case stream
        case oneShot
    }

    package static let errorWindow: TimeInterval = 60

    package private(set) var taskRunning = false
    package private(set) var streaming = false
    package private(set) var streamDisplay: UInt32?
    package private(set) var oneShotOnly = false
    private var errors: [Date] = []

    package init() {}

    /// A task's model loop starts: the stream starts, when Screen Recording is granted and the stream has not failed twice.
    package mutating func taskStarted(granted: Bool) -> Action {
        taskRunning = true
        guard granted, !oneShotOnly, !streaming else { return .none }
        streaming = true
        return .start(display: streamDisplay)
    }

    /// The one place every task ends.
    package mutating func taskEnded() -> Action {
        taskRunning = false
        guard streaming else { return .none }
        streaming = false
        streamDisplay = nil
        return .stop
    }

    /// A picture of `display` is wanted. The stream serves it when it runs; another display changes the filter first.
    package mutating func take(display: UInt32, granted: Bool) -> (take: Take, action: Action)? {
        guard granted else { return nil }
        guard taskRunning, streaming, !oneShotOnly else { return (.oneShot, .none) }
        if let current = streamDisplay, current != display {
            streamDisplay = display
            return (.stream, .changeDisplay(display))
        }
        streamDisplay = display
        return (.stream, .none)
    }

    /// The stream stopped with an error. The next take starts it again; a second error within 60 s switches to one-shot captures.
    package mutating func streamFailed(at now: Date) {
        streaming = false
        errors = errors.filter { now.timeIntervalSince($0) <= Self.errorWindow } + [now]
        if errors.count >= 2 { oneShotOnly = true }
    }

    /// Whether the next take should start the stream again after an error.
    package mutating func restartIfNeeded(granted: Bool) -> Action {
        guard taskRunning, granted, !oneShotOnly, !streaming else { return .none }
        streaming = true
        return .start(display: streamDisplay)
    }

    /// Desktop mode turned off: the error count starts again.
    package mutating func modeTurnedOff() {
        oneShotOnly = false
        errors = []
    }
}
