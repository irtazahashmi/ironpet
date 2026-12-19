import Foundation

/// Whether a frame of the screen picture can be sent: a frame the stream did not finish, or one that is blank, is dropped and taken again.
/// A blank frame is judged outside the areas ironpet paints black on purpose, so a window the privacy rules hide never counts as blank.
package enum DesktopFrameCheck {
    /// The status of a stream frame. The raw values are those of `SCFrameStatus`.
    package enum StreamStatus: Int, Sendable {
        case complete = 0
        case idle = 1
        case blank = 2
        case suspended = 3
        case started = 4
        case stopped = 5
    }

    package enum Verdict: Equatable, Sendable {
        case usable
        case blank
    }

    /// The size of the picture the print was made from.
    package struct Stats: Equatable, Sendable {
        package var width: Int
        package var height: Int
        package init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    package struct Judgement: Equatable, Sendable {
        package var verdict: Verdict
        /// The share of the picture that is painted on purpose, 0 to 1.
        package var blankedShare: Double
        /// The share of the picture that holds a covered box, 0 to 1.
        package var coveredShare: Double = 0
    }

    /// Spread (largest minus smallest cell) under this, with no edge, is a blank frame.
    package static let minSpread = 4
    /// Two neighbouring cells that differ by this much make an edge.
    package static let edgeStep = 2

    /// A frame is accepted only when the stream marked it complete. Checked before any other test.
    package static func accept(status: StreamStatus) -> Bool { status == .complete }

    /// `print` is the grey print of the frame as it will be sent, `blanked` the pixel rects of the picture that are painted on purpose.
    /// `onPurpose` says the front window was painted over for a privacy reason. Without it, a picture painted all over means the blank
    /// rects are wrong (a window the stream does not even contain), not that everything is private, so it counts as blank and the
    /// retake and the one-shot capture run.
    package static func usable(print: DesktopPixelPrint, stats: Stats, blanked: [DesktopRect], onPurpose: Bool = true, covered: [DesktopRect] = []) -> Judgement {
        let width = print.width, height = print.height
        guard width > 0, height > 0, print.cells.count >= width * height, stats.width > 0, stats.height > 0 else {
            return Judgement(verdict: .blank, blankedShare: 0)
        }
        let sx = Double(stats.width) / Double(width), sy = Double(stats.height) / Double(height)
        var skipped = [Bool](repeating: false, count: width * height)
        var skippedCount = 0, blankedCount = 0, coveredCount = 0
        func inside(_ rect: DesktopRect, _ centre: DesktopPoint) -> Bool {
            centre.x >= rect.x && centre.x <= rect.x + rect.width && centre.y >= rect.y && centre.y <= rect.y + rect.height
        }
        for row in 0..<height {
            for column in 0..<width {
                let centre = DesktopPoint(x: (Double(column) + 0.5) * sx, y: (Double(row) + 0.5) * sy)
                let isBlank = blanked.contains { inside($0, centre) }
                let isCovered = covered.contains { inside($0, centre) }
                if isBlank { blankedCount += 1 }
                if isCovered { coveredCount += 1 }
                if isBlank || isCovered {
                    skipped[row * width + column] = true
                    skippedCount += 1
                }
            }
        }
        let cells = Double(width * height)
        let share = Double(blankedCount) / cells, coveredShare = Double(coveredCount) / cells
        // Nothing is left to judge: the whole picture is painted. That is fine only when it was painted on purpose, which covered boxes are.
        guard skippedCount < width * height else {
            return Judgement(verdict: onPurpose || coveredCount > 0 ? .usable : .blank, blankedShare: share, coveredShare: coveredShare)
        }
        var low = 255, high = 0, edge = false
        for row in 0..<height {
            for column in 0..<width where !skipped[row * width + column] {
                let value = Int(print.cells[row * width + column])
                low = min(low, value)
                high = max(high, value)
                if column + 1 < width, !skipped[row * width + column + 1], abs(Int(print.cells[row * width + column + 1]) - value) >= edgeStep { edge = true }
                if row + 1 < height, !skipped[(row + 1) * width + column], abs(Int(print.cells[(row + 1) * width + column]) - value) >= edgeStep { edge = true }
            }
        }
        let blank = high - low < minSpread && !edge
        return Judgement(verdict: blank ? .blank : .usable, blankedShare: share, coveredShare: coveredShare)
    }
}

/// A frame the feed took: the picture, and the grey print of the picture as it was painted, when the feed could make one.
package struct DesktopFrameShot: Sendable {
    package var picture: DesktopPicture
    package var print: DesktopPixelPrint?
    package init(picture: DesktopPicture, print: DesktopPixelPrint? = nil) {
        self.picture = picture
        self.print = print
    }
}

/// Which capture path a take uses.
package enum DesktopFrameSource: Sendable {
    case stream
    case oneShot
}

/// What one picture of the screen came to: the picture, or none, and the Helper log lines of the frames dropped on the way.
package struct DesktopFrameOutcome: Sendable {
    package var picture: DesktopPicture?
    package var log: [String]
    package var blankedShare: Double
    /// The grey print of the picture used, when the feed made one, and which capture path gave it.
    package var print: DesktopPixelPrint?
    package var origin: DesktopFrameOrigin = .stream
    package var coveredShare: Double = 0
}

/// Takes the picture of a step: a frame that is incomplete or blank is dropped and taken again twice, 0.2 s apart. After that one
/// one-shot capture of the display is taken. When that is blank as well there is no picture, and the step works from the window's text.
package struct DesktopFrameRetake {
    package static let retakes = 2
    package static let interval: TimeInterval = 0.2
    package static let droppedPrefix = "Dropped a blank screen frame"
    package static let oneShotLine = "Used a one-shot capture"
    package static let textLine = "No usable picture, sent the window's text"

    package let sleep: (TimeInterval) -> Void

    package init(sleep: @escaping (TimeInterval) -> Void) { self.sleep = sleep }

    /// `take` gives the next frame of the stream (nil when none is complete), `oneShot` the capture of the display. `blanked` and `stats`
    /// say what the frame check leaves out.
    package func run(stats: DesktopFrameCheck.Stats, blanked: [DesktopRect], onPurpose: Bool = true, covered: [DesktopRect] = [], take: (DesktopFrameSource) -> DesktopFrameShot?) -> DesktopFrameOutcome {
        var log: [String] = []
        func judged(_ shot: DesktopFrameShot?) -> (shot: DesktopFrameShot, share: Double, covered: Double)? {
            guard let shot else { return nil }
            guard let print = shot.print else { return (shot, 0, 0) }
            let judgement = DesktopFrameCheck.usable(print: print, stats: stats, blanked: blanked, onPurpose: onPurpose, covered: covered)
            return judgement.verdict == .usable ? (shot, judgement.blankedShare, judgement.coveredShare) : nil
        }
        var attempt = 0
        while attempt <= Self.retakes {
            let frame = take(.stream)
            if let good = judged(frame) { return DesktopFrameOutcome(picture: good.shot.picture, log: log, blankedShare: good.share, print: good.shot.print, origin: .stream, coveredShare: good.covered) }
            let reason = frame == nil ? "incomplete" : "blank"
            if attempt < Self.retakes {
                log.append("\(Self.droppedPrefix) (reason: \(reason)), retake \(attempt + 1)")
                sleep(Self.interval)
            } else {
                log.append("\(Self.droppedPrefix) (reason: \(reason)), no retake left")
            }
            attempt += 1
        }
        if let good = judged(take(.oneShot)) {
            log.append(Self.oneShotLine)
            return DesktopFrameOutcome(picture: good.shot.picture, log: log, blankedShare: good.share, print: good.shot.print, origin: .oneShotDisplay, coveredShare: good.covered)
        }
        log.append(Self.textLine)
        return DesktopFrameOutcome(picture: nil, log: log, blankedShare: 0, print: nil, origin: .oneShotDisplay)
    }
}
