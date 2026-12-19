import Foundation

/// What the frame JSON says about the working region (part AY, S580): the region in display points, the scale of the display it was
/// taken from, the scale of the picture the model got, and that picture's size in pixels.
package struct DesktopRegionFacts: Codable, Equatable {
    package var x: Double
    package var y: Double
    package var width: Double
    package var height: Double
    package var sourceScale: Double
    package var outputScale: Double
    package var pixelWidth: Int
    package var pixelHeight: Int

    package init(x: Double, y: Double, width: Double, height: Double, sourceScale: Double, outputScale: Double, pixelWidth: Int, pixelHeight: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.sourceScale = sourceScale
        self.outputScale = outputScale
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// A part of the screen the model keeps looking at in full resolution while it works: a game board, a canvas, small text. The model sets
/// it with `screenshot(region:, keep: true)`; from then on every screen block carries a picture of it after the main picture. The size
/// has no fixed value of its own: it is the display's own pixels, scaled down only to fit 1,024 pixels on the long edge and 600,000 pixels
/// in all (about 800 input tokens).
package struct DesktopWorkingRegion: Equatable {
    package static let longEdge = 1_024
    package static let maxPixels = 600_000
    /// The window may move this far before the region goes with it.
    package static let windowTolerance = 2.0

    /// The region in display points (global coordinates).
    package var rect: DesktopRect
    package var display: DesktopRect
    /// 1 based, as the main picture's map counts them.
    package var displayNumber: Int
    /// The display's backing scale: pixels per point at full resolution.
    package var sourceScale: Double
    /// The front window the region lies in when it was set. Nil when it was not known.
    package var window: DesktopRect?
    /// The size of the main picture, which click_at, hover and drag take pixels of.
    package var mainWidth: Int
    package var mainHeight: Int

    package init(rect: DesktopRect, display: DesktopRect, displayNumber: Int, sourceScale: Double, window: DesktopRect?, mainWidth: Int, mainHeight: Int) {
        self.rect = rect
        self.display = display
        self.displayNumber = displayNumber
        self.sourceScale = sourceScale > 0 ? sourceScale : 1
        self.window = window
        self.mainWidth = mainWidth
        self.mainHeight = mainHeight
    }

    /// 1 for the display's own pixels, below 1 when the region had to be scaled down to the budget. Never above 1.
    private var factor: Double {
        let nativeWidth = rect.width * sourceScale, nativeHeight = rect.height * sourceScale
        guard nativeWidth > 0, nativeHeight > 0 else { return 1 }
        let byEdge = Double(Self.longEdge) / max(nativeWidth, nativeHeight)
        let byPixels = (Double(Self.maxPixels) / (nativeWidth * nativeHeight)).squareRoot()
        return min(1, byEdge, byPixels)
    }

    /// The picture's size in pixels.
    package var pixelSize: (width: Int, height: Int) {
        // Rounded down, so the budget is never passed by a rounding up.
        (max(1, Int((rect.width * sourceScale * factor + 1e-6).rounded(.down))), max(1, Int((rect.height * sourceScale * factor + 1e-6).rounded(.down))))
    }

    /// Pixels of the picture per display point.
    package var outputScale: Double { sourceScale * factor }

    /// The long edge to ask the capture for.
    package var captureLongEdge: Int { max(pixelSize.width, pixelSize.height) }

    /// The pixel of the main picture that region pixel (x, y) shows.
    package func mainPixel(x: Double, y: Double) -> (x: Double, y: Double) {
        guard outputScale > 0, display.width > 0, display.height > 0 else { return (0, 0) }
        let pointX = rect.x + x / outputScale, pointY = rect.y + y / outputScale
        return ((pointX - display.x) * Double(mainWidth) / display.width, (pointY - display.y) * Double(mainHeight) / display.height)
    }

    /// Whether the region still belongs to what is on screen: the same display, the window where it was, and not closed.
    package func stillValid(window now: DesktopRect?, display nowDisplay: DesktopRect, displayNumber number: Int) -> Bool {
        guard number == displayNumber, Self.same(nowDisplay, display, tolerance: 0.5) else { return false }
        guard let before = window else { return true }
        guard let now else { return false }
        return Self.same(now, before, tolerance: Self.windowTolerance)
    }

    private static func same(_ a: DesktopRect, _ b: DesktopRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    private static func number(_ value: Double, places: Int = 3) -> String {
        let scale = pow(10.0, Double(places))
        let rounded = (value * scale).rounded() / scale
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        var text = String(format: "%.\(places)f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }

    /// The screen block's line (decision 9): where the region is, its scale, and how to get back to pixels of the main picture.
    package var line: String {
        let k = outputScale > 0 && display.width > 0 ? Double(mainWidth) / display.width / outputScale : 0
        let a = (rect.x - display.x) * (display.width > 0 ? Double(mainWidth) / display.width : 0)
        let b = (rect.y - display.y) * (display.height > 0 ? Double(mainHeight) / display.height : 0)
        let scale = Self.number(outputScale)
        let point = outputScale > 0 ? Self.number(1 / outputScale) : "1"
        return "Working region: \(Self.number(rect.width, places: 0))×\(Self.number(rect.height, places: 0)) points at (\(Self.number(rect.x, places: 0)), \(Self.number(rect.y, places: 0))) "
            + "on display \(displayNumber), shown in the next picture at \(scale)× (1 region pixel = \(point) point\(point == "1" ? "" : "s")). "
            + "click_at, hover and drag still take pixels of the main picture: region pixel (rx, ry) is main-picture pixel "
            + "(\(Self.number(a)) + rx × \(Self.number(k)), \(Self.number(b)) + ry × \(Self.number(k)))."
    }

    /// The Helper log line: "Working region 269×564 points at (2210, 600), native 1.0×".
    package var logLine: String {
        "Working region \(Self.number(rect.width, places: 0))×\(Self.number(rect.height, places: 0)) points at (\(Self.number(rect.x, places: 0)), \(Self.number(rect.y, places: 0))), native \(String(format: "%.1f", sourceScale))×"
    }

    package var facts: DesktopRegionFacts {
        let size = pixelSize
        return DesktopRegionFacts(x: rect.x, y: rect.y, width: rect.width, height: rect.height, sourceScale: sourceScale, outputScale: outputScale,
                                  pixelWidth: size.width, pixelHeight: size.height)
    }

    /// Input tokens a picture of this size costs, about one per 750 pixels.
    package static func estimatedTokens(width: Int, height: Int) -> Int { width * height / 750 }
}

/// The `sequence` and `gap_ms` of the `key` tool (part AY, S578).
package enum DesktopKeyList {
    package static let maxKeys = 20
    package static let defaultGap = 30
    package static let gapRange = 20...500

    package struct Problem: Error, Equatable { package var message: String }
    package struct Parsed: Equatable {
        package var combos: [String]
        package var gapMs: Int
    }

    /// The combinations to press, in order. A plain `combo` is a sequence of one.
    package static func parse(_ args: [String: Any]) -> Result<Parsed, Problem> {
        let gap = DesktopToolCall.int(args["gap_ms"]) ?? defaultGap
        guard gapRange.contains(gap) else { return .failure(Problem(message: "gap_ms is between 20 and 500.")) }
        if let list = args["sequence"] as? [Any] {
            let combos = list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !combos.isEmpty else { return .failure(Problem(message: "sequence needs at least one key.")) }
            guard combos.count <= maxKeys else { return .failure(Problem(message: "sequence takes at most \(maxKeys) keys.")) }
            return .success(Parsed(combos: combos, gapMs: gap))
        }
        if let combo = (args["combo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !combo.isEmpty {
            return .success(Parsed(combos: [combo], gapMs: gap))
        }
        return .failure(Problem(message: "key needs a combo or a sequence."))
    }

    /// The combinations of a `key` call, for the checks that look at what is pressed.
    package static func combos(of call: DesktopToolCall) -> [String] {
        if let list = call.args["sequence"] as? [Any] { return list.compactMap { $0 as? String } }
        return (call.args["combo"] as? String).map { [$0] } ?? []
    }
}
