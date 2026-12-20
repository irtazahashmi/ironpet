import Foundation

/// How bright a picture of the screen is: the whole frame, and the region of the front window. A window region that is black while the
/// rest of the display has content, and that ironpet did not paint on purpose, is a capture that failed for that window. Measured on the
/// 32 x 32 grey print of the frame as it will be sent.
package struct DesktopFrameBrightness: Equatable, Sendable {
    /// A region with a mean under this and a spread under `blackSpread` is black. A dark-mode window has a higher mean and text edges.
    package static let blackMean = 0.04
    package static let blackSpread = 4

    package struct Region: Equatable, Sendable {
        /// 0 to 1.
        package var mean: Double
        /// Largest cell minus smallest, 0 to 255.
        package var spread: Int
        package var isBlack: Bool { mean < DesktopFrameBrightness.blackMean && spread < DesktopFrameBrightness.blackSpread }
    }

    /// The mean of every cell of the picture, 0 to 1.
    package var mean: Double
    /// The front window's region without the cells painted on purpose. Nil when there is no front window, or all of it is painted.
    package var region: Region?
    /// The share of the picture painted on purpose, 0 to 1.
    package var paintedShare: Double

    /// True when the front window's region is black and was not painted over on purpose.
    package var regionIsBlack: Bool { region?.isBlack ?? false }

    /// `window` and `blanked` are pixel rects of the picture of `stats` size.
    package static func measure(print: DesktopPixelPrint, stats: DesktopFrameCheck.Stats, window: DesktopRect?, blanked: [DesktopRect]) -> DesktopFrameBrightness {
        let width = print.width, height = print.height
        guard width > 0, height > 0, print.cells.count >= width * height, stats.width > 0, stats.height > 0 else {
            return DesktopFrameBrightness(mean: 0, region: nil, paintedShare: 0)
        }
        let sx = Double(stats.width) / Double(width), sy = Double(stats.height) / Double(height)
        func inside(_ rect: DesktopRect, _ point: DesktopPoint) -> Bool {
            point.x >= rect.x && point.x <= rect.x + rect.width && point.y >= rect.y && point.y <= rect.y + rect.height
        }
        var total = 0, painted = 0
        var regionSum = 0, regionCount = 0, low = 255, high = 0
        for row in 0..<height {
            for column in 0..<width {
                let value = Int(print.cells[row * width + column])
                total += value
                let centre = DesktopPoint(x: (Double(column) + 0.5) * sx, y: (Double(row) + 0.5) * sy)
                let onPurpose = blanked.contains { inside($0, centre) }
                if onPurpose { painted += 1 }
                if let window, !onPurpose, inside(window, centre) {
                    regionSum += value
                    regionCount += 1
                    low = min(low, value)
                    high = max(high, value)
                }
            }
        }
        let cells = Double(width * height)
        let region = regionCount > 0 ? Region(mean: Double(regionSum) / Double(regionCount) / 255, spread: high - low) : nil
        return DesktopFrameBrightness(mean: Double(total) / cells / 255, region: region, paintedShare: Double(painted) / cells)
    }
}

/// Where the picture the model got came from.
package enum DesktopFrameOrigin: Equatable, Sendable {
    case stream
    case oneShotDisplay
    /// A capture of the front window itself, drawn into the display's picture.
    case window

    package var logName: String {
        switch self {
        case .stream: return "stream"
        case .oneShotDisplay: return "one-shot display"
        case .window: return "window"
        }
    }
}

/// Why part of the front window is painted over in the picture.
package enum DesktopFramePainted: String, Equatable, Sendable {
    case no
    /// The whole window, because it could not be checked for password fields.
    case unread
    /// A password field, or a window the privacy rules refuse.
    case privacy
}

/// What was measured about the picture the helper used for one step. It goes to the Helper log, and the hand-over rule reads it.
package struct DesktopFrameFacts: Equatable, Sendable {
    package var app: String
    package var origin: DesktopFrameOrigin
    /// Nil when the feed made no grey print of the frame.
    package var mean: Double?
    package var windowMean: Double?
    package var painted: DesktopFramePainted
    /// The share of the picture painted on purpose, 0 to 1.
    package var paintedShare: Double
    /// The window region stayed black after the window capture and the display capture.
    package var blackAfterAllCaptures = false
    /// The front window's tree was read this step.
    package var treeRead = true
    /// When the frame was taken and when the last action ended, for the saved frames.
    package var capturedAt: Date?
    package var actionEnd: Date?
    /// The parts of the picture painted over, in picture pixels, and why.
    package var blanks: [Blank] = []
    /// Windows of ironpet itself left out of the blanks: the stream does not contain them, so painting them hid the real screen.
    package var ownWindowsSkipped = 0
    /// What the check after the last drag found: "no effect", what changed, or "not checked". Nil when no drag came before this frame.
    package var dragCheck: String?
    /// The measures of that check: the path box, the verdict, the changed share and the two capture times. Nil with `dragCheck`.
    package var dragDetail: DesktopDragDetail?
    /// The app the last pixel click was aimed at, as the owner lookup chose it. Nil when no pixel click came before this frame.
    package var clickOwner: String?
    /// The ironpet windows drawn as grey boxes, in picture pixels, and the share of the picture they hold, 0 to 1.
    package var covered: [DesktopCoveredBox] = []
    package var coveredShare = 0.0
    /// The front window is one the capture rule would refuse (a local file, a browser page, an unreadable address): the picture is not saved.
    package var pageNotStorable = false
    /// How the picture was made: its table entry, size, scale and tiles.
    package var picture: DesktopPictureFacts?

    package struct Blank: Equatable, Codable, Sendable {
        package var x: Double
        package var y: Double
        package var width: Double
        package var height: Double
        package var reason: String
        /// The owner of a blanked window and its layer, so a blank can be traced to the window that caused it.
        package var bundleId: String?
        package var layer: Int?
        package init(x: Double, y: Double, width: Double, height: Double, reason: String, bundleId: String? = nil, layer: Int? = nil) {
            self.bundleId = bundleId
            self.layer = layer
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.reason = reason
        }
    }

    package init(app: String, origin: DesktopFrameOrigin, brightness: DesktopFrameBrightness?, painted: DesktopFramePainted, paintedShare: Double,
                 blackAfterAllCaptures: Bool = false, treeRead: Bool = true) {
        self.app = app
        self.origin = origin
        self.mean = brightness?.mean
        self.windowMean = brightness?.region?.mean
        self.painted = painted
        self.paintedShare = brightness?.paintedShare ?? paintedShare
        self.blackAfterAllCaptures = blackAfterAllCaptures
        self.treeRead = treeRead
    }

    static func level(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "n/a" }

    /// "Frame: source stream, mean 0.43, front window Calendar mean 0.31 (painted: no), painted 4 %". No picture data, no window text.
    package var logLine: String {
        let name = app.isEmpty ? "none" : app
        return "Frame: source \(origin.logName), mean \(Self.level(mean)), front window \(name) mean \(Self.level(windowMean)) (painted: \(painted.rawValue)), painted \(Int((paintedShare * 100).rounded())) %"
    }

    package var sourceFileName: String { origin.logName.replacingOccurrences(of: " ", with: "-") }

    /// What the model reads when the window's capture stayed black after every capture.
    package var blackText: String {
        "No usable picture of \(app.isEmpty ? "the window" : "\(app)'s window") this step: the capture came back black (mean \(Self.level(windowMean ?? mean)))."
    }

    /// The hand-over rule lets a "black" or "hidden" hand-over through only when this is true: black after every capture and no tree.
    package var measuredBlack: Bool { blackAfterAllCaptures && !treeRead }
}
