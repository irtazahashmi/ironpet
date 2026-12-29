import Foundation

// The desktop agent's `capture` tool: a picture of one element, a region or a window, kept on the clipboard or in a temporary file.
// These are the types the service, the screen and the Mac adapters share. Foundation only, so the core compiles on Linux.

/// Where a capture is taken from and where it goes.
package struct DesktopCaptureRequest {
    package enum Target {
        /// The front window of the app (a name or bundle id).
        case front(app: String)
        /// One element of the latest read, by its ref.
        case element(ref: String)
        /// A listed window.
        case window(DesktopWindowListing)
        /// A rectangle of the latest screenshot. `app` is nil when that picture showed a whole display. `window` is the title of the
        /// window it showed.
        case region(pixels: DesktopRect, map: DesktopShotMap, app: String?, window: String?)
    }

    package enum Destination: Equatable {
        /// The clipboard, and the temporary file too.
        case clipboard
        /// Only the temporary file.
        case file
    }

    package var target: Target
    package var destination: Destination
    /// A few words for the pill and the file name.
    package var label: String
    /// Nil for a picture. A number of seconds (1...30) records a video of that length instead.
    package var seconds: Int?

    package init(target: Target, destination: Destination = .clipboard, label: String = "", seconds: Int? = nil) {
        self.target = target
        self.destination = destination
        self.label = label
        self.seconds = seconds
    }
}

/// A picture the capturer took.
package struct DesktopCapturedImage: Equatable {
    /// The cropped picture in native pixels, at most 4096 on its long edge.
    package var png: Data
    /// The same picture with its long edge at most 800, which is what the model and the pill see.
    package var preview: Data
    package var pixelWidth: Int
    package var pixelHeight: Int

    package init(png: Data, preview: Data, pixelWidth: Int, pixelHeight: Int) {
        self.png = png
        self.preview = preview
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// What a finished capture gives back.
package struct DesktopCaptured: Equatable {
    package var image: DesktopCapturedImage
    /// The temporary file that holds the picture.
    package var path: String
    package var onClipboard: Bool
    /// Where it came from, for the log and the model: "Notes, window \"Draft\"".
    package var source: String
    package var label: String
    /// The length of the video when this is a recording. Then `image` is its first frame and `path` an `.mp4` file.
    package var seconds: Int?

    package init(image: DesktopCapturedImage, path: String, onClipboard: Bool, source: String, label: String, seconds: Int? = nil) {
        self.image = image
        self.path = path
        self.onClipboard = onClipboard
        self.source = source
        self.label = label
        self.seconds = seconds
    }
}

/// Why nothing was captured. `refused` means a privacy rule said no, which the pill shows as "Not captured: <reason>".
package struct DesktopCaptureFailure: Error, Equatable {
    package var message: String
    package var refused: Bool

    package init(_ message: String, refused: Bool = false) {
        self.message = message
        self.refused = refused
    }
}

/// What the pill shows after a capture: a small picture and one line. The picture is nil for a refusal.
package struct DesktopCapturePreview: Equatable, Sendable {
    package var thumbnail: Data?
    package var line: String

    package init(thumbnail: Data?, line: String) {
        self.thumbnail = thumbnail
        self.line = line
    }
}

/// How a picture is cut: the frame it shows, the part to keep and the parts to paint black, all in screen points. The adapter turns them
/// into the pixels of the picture it took, so the same plan fits a Retina window and a scaled one.
package struct DesktopCapturePlan: Equatable {
    /// The window or display the picture shows, in screen points.
    package var frame: DesktopRect
    /// The part to keep. Inside `frame`.
    package var crop: DesktopRect
    /// Parts to paint black, inside `crop` (a password field).
    package var blanking: [DesktopRect]

    package init(frame: DesktopRect, crop: DesktopRect, blanking: [DesktopRect] = []) {
        self.frame = frame
        self.crop = crop
        self.blanking = blanking
    }
}

/// Pure geometry for a capture.
package enum DesktopCaptureGeometry {
    /// The smallest side of a picture worth taking, in the units of the request (points for an element, pixels of the screenshot for a region).
    package static let minimumSide = 4.0
    /// The longest side of a picture, in pixels.
    package static let maxLongEdge = 4096
    /// The longest side of the copy the model sees, in pixels.
    package static let previewLongEdge = 800

    package static func intersection(_ a: DesktopRect, _ b: DesktopRect) -> DesktopRect? {
        let left = max(a.x, b.x), top = max(a.y, b.y)
        let right = min(a.x + a.width, b.x + b.width), bottom = min(a.y + a.height, b.y + b.height)
        guard right > left, bottom > top else { return nil }
        return DesktopRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The crop for an element: its frame cut to the picture's frame. Nil when it is empty, under 4x4 points, or outside the frame.
    package static func crop(element: DesktopRect, in frame: DesktopRect) -> DesktopRect? {
        guard element.width >= minimumSide, element.height >= minimumSide, let cut = intersection(element, frame),
              cut.width >= minimumSide, cut.height >= minimumSide else { return nil }
        return cut
    }

    /// The crop for a rectangle of pixels of a screenshot, in screen points. Nil when it is under 4x4 pixels or outside the picture.
    package static func crop(pixels: DesktopRect, map: DesktopShotMap) -> DesktopRect? {
        guard pixels.width >= minimumSide, pixels.height >= minimumSide else { return nil }
        let picture = DesktopRect(x: 0, y: 0, width: map.pixelWidth, height: map.pixelHeight)
        guard let inside = intersection(pixels, picture), inside.width >= minimumSide, inside.height >= minimumSide else { return nil }
        let origin = map.screenPoint(x: inside.x, y: inside.y)
        return DesktopRect(x: origin.x, y: origin.y, width: inside.width / map.pixelWidth * map.window.width,
                           height: inside.height / map.pixelHeight * map.window.height)
    }

    /// The password fields that fall inside the crop, as the parts to paint black.
    package static func blanking(secure: [DesktopRect], in crop: DesktopRect) -> [DesktopRect] {
        secure.compactMap { intersection($0, crop) }
    }

    /// A rectangle of screen points as whole pixels of a picture of `frame`, counted from the picture's top-left corner. Nil when it
    /// has no area in the picture.
    package static func pixels(of rect: DesktopRect, in frame: DesktopRect, imageWidth: Int, imageHeight: Int) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard frame.width > 0, frame.height > 0, imageWidth > 0, imageHeight > 0 else { return nil }
        let scaleX = Double(imageWidth) / frame.width, scaleY = Double(imageHeight) / frame.height
        let left = Int(((rect.x - frame.x) * scaleX).rounded(.down)), top = Int(((rect.y - frame.y) * scaleY).rounded(.down))
        let right = Int(((rect.x + rect.width - frame.x) * scaleX).rounded(.up)), bottom = Int(((rect.y + rect.height - frame.y) * scaleY).rounded(.up))
        let x = max(0, left), y = max(0, top)
        let width = min(imageWidth, right) - x, height = min(imageHeight, bottom) - y
        guard width > 0, height > 0 else { return nil }
        return (x, y, width, height)
    }

    /// The size a picture is scaled to so its long edge is at most `longEdge`. The same size when it is smaller already.
    package static func fitted(width: Int, height: Int, longEdge: Int) -> (width: Int, height: Int) {
        let long = max(width, height)
        guard long > longEdge, long > 0 else { return (width, height) }
        let factor = Double(longEdge) / Double(long)
        return (max(1, Int((Double(width) * factor).rounded())), max(1, Int((Double(height) * factor).rounded())))
    }
}

/// Takes the picture. The Mac one uses ScreenCaptureKit. It always leaves ironpet's own windows out of a picture of a display.
package protocol DesktopCapturer: AnyObject {
    /// A picture of one window, cropped and with the plan's blanking painted. Nil when it cannot be taken.
    func captureWindow(id: UInt32, pid: Int32, plan: DesktopCapturePlan) -> DesktopCapturedImage?
    /// A picture of one display, cropped and with the plan's blanking painted. Nil when it cannot be taken.
    func captureDisplay(id: UInt32, plan: DesktopCapturePlan) -> DesktopCapturedImage?
}

/// Takes nothing. The default, so a test or a run without a screen never captures.
package final class IdleDesktopCapturer: DesktopCapturer {
    package init() {}
    package func captureWindow(id: UInt32, pid: Int32, plan: DesktopCapturePlan) -> DesktopCapturedImage? { nil }
    package func captureDisplay(id: UInt32, plan: DesktopCapturePlan) -> DesktopCapturedImage? { nil }
}

/// What a recording is asked to record.
package struct DesktopRecordingJob {
    package enum Source: Equatable {
        case window(id: UInt32, pid: Int32)
        case display(id: UInt32)
    }

    package var source: Source
    /// The frame and the part to keep, in screen points. There is no blanking: a recording with a password field in it is refused.
    package var plan: DesktopCapturePlan
    /// The file to write, an `.mp4`.
    package var output: URL
    /// Windows of refused apps and private windows, left out of a recording of a display. ironpet's own windows are always left out.
    package var refusedWindows: [UInt32]

    package init(source: Source, plan: DesktopCapturePlan, output: URL, refusedWindows: [UInt32] = []) {
        self.source = source
        self.plan = plan
        self.output = output
        self.refusedWindows = refusedWindows
    }
}

/// Records a few seconds of a window or a display as H.264 video with no sound and no pointer. The Mac one uses ScreenCaptureKit.
package protocol DesktopRecorder: AnyObject {
    /// Starts writing `job.output`. False when it cannot start.
    func start(_ job: DesktopRecordingJob) -> Bool
    /// Ends the recording and finishes the file so it plays. Returns the first frame, or nil when no frame was recorded or the file failed.
    func stop() -> DesktopCapturedImage?
    /// Ends the recording and leaves no usable file. The caller deletes the file.
    func cancel()
}

/// Records nothing. The default.
package final class IdleDesktopRecorder: DesktopRecorder {
    package init() {}
    package func start(_ job: DesktopRecordingJob) -> Bool { false }
    package func stop() -> DesktopCapturedImage? { nil }
    package func cancel() {}
}

/// Pure geometry of a recording.
package enum DesktopRecordingGeometry {
    /// The longest side of a video, in pixels.
    package static let maxLongEdge = 1920
    package static let framesPerSecond = 30

    /// The size of the video: the crop in points times the display's pixels per point, scaled down to at most 1920 on the long edge, and
    /// even, because H.264 needs even sides.
    package static func outputSize(crop: DesktopRect, pointPixelScale: Double) -> (width: Int, height: Int) {
        let scale = pointPixelScale > 0 ? pointPixelScale : 1
        let native = (width: max(2, Int((crop.width * scale).rounded())), height: max(2, Int((crop.height * scale).rounded())))
        let fit = DesktopCaptureGeometry.fitted(width: native.width, height: native.height, longEdge: maxLongEdge)
        return (max(2, fit.width - fit.width % 2), max(2, fit.height - fit.height % 2))
    }

    /// The part to record, in points from the top-left corner of the window or display the stream shows.
    package static func sourceRect(of plan: DesktopCapturePlan) -> DesktopRect {
        DesktopRect(x: plan.crop.x - plan.frame.x, y: plan.crop.y - plan.frame.y, width: plan.crop.width, height: plan.crop.height)
    }

    /// The windows a recording of a display leaves out: ironpet's own, and the refused ones.
    package static func excludedWindows(all: [(id: UInt32, pid: Int32, bundleId: String?)], ownPid: Int32, refused: [UInt32]) -> [UInt32] {
        var seen = Set<UInt32>()
        return (DesktopOverlayWindows.excluded(windows: all, ownPid: ownPid) + refused.filter { id in all.contains { $0.id == id } })
            .filter { seen.insert($0).inserted }
    }

    package static func excludedWindows(all: [(id: UInt32, pid: Int32)], ownPid: Int32, refused: [UInt32]) -> [UInt32] {
        var seen = Set<UInt32>()
        return (DesktopOverlayWindows.excluded(windows: all, ownPid: ownPid) + refused.filter { id in all.contains { $0.id == id } })
            .filter { seen.insert($0).inserted }
    }
}

/// What the privacy rules look like at one moment of a recording.
package struct DesktopRecordingInputs: Equatable {
    package enum Block: Equatable { case paused, locked }
    package struct Window: Equatable {
        package var frame: DesktopRect
        /// An excluded app, a password manager or a private window.
        package var refused: Bool

        package init(frame: DesktopRect, refused: Bool) {
            self.frame = frame
            self.refused = refused
        }
    }

    package var block: Block?
    /// The windows on the recorded display. Empty for a recording of one window, which shows nothing but that window.
    package var windows: [Window]
    /// The recorded area, in screen points.
    package var region: DesktopRect
    /// The recorded window is gone, its app is now excluded, or its title is now private.
    package var recordedWindowRefused: Bool
    /// The focused element is a password field.
    package var focusIsSecure: Bool

    package init(block: Block? = nil, windows: [Window] = [], region: DesktopRect, recordedWindowRefused: Bool = false, focusIsSecure: Bool = false) {
        self.block = block
        self.windows = windows
        self.region = region
        self.recordedWindowRefused = recordedWindowRefused
        self.focusIsSecure = focusIsSecure
    }
}

/// Pure: says whether a recording in progress must stop and why. The reason never names an excluded app.
package enum DesktopRecordingGuard {
    package static func reason(_ inputs: DesktopRecordingInputs) -> String? {
        switch inputs.block {
        case .locked: return "the screen was locked"
        case .paused: return "capture was paused"
        case nil: break
        }
        if inputs.recordedWindowRefused { return "the recorded window became private or excluded from capture" }
        if inputs.focusIsSecure { return "a password field took the focus" }
        if inputs.windows.contains(where: { $0.refused && DesktopCaptureGeometry.intersection($0.frame, inputs.region) != nil }) {
            return "a private or excluded window moved into the recorded area"
        }
        return nil
    }
}

/// How long the guard waits between checks, in seconds. A recording stops within this long of a rule changing.
package let desktopRecordingCheckInterval = 0.5

/// The clipboard, for a picture the agent pastes. The first write of a request keeps what was there, and `restoreIfUnchanged` puts it back.
package protocol DesktopClipboard: AnyObject {
    /// Puts the picture on the clipboard. False when it did not land.
    func put(png: Data) -> Bool
    /// Puts a file on the clipboard as a file URL, which chat and mail apps attach on paste. False when it did not land.
    func put(file: URL) -> Bool
    /// The request ended. Puts back what the clipboard held before the first write, unless something else wrote to it since.
    func restoreIfUnchanged()
}

/// Does nothing. The default.
package final class IdleDesktopClipboard: DesktopClipboard {
    package init() {}
    package func put(png: Data) -> Bool { false }
    package func put(file: URL) -> Bool { false }
    package func restoreIfUnchanged() {}
}

/// The temporary files of captures. They outlive the request, so the agent can attach one after the clipboard is restored, and go when
/// the conversation is cleared, when desktop mode turns off, and when ironpet quits or launches.
package final class DesktopCaptureFiles: @unchecked Sendable {
    package let directory: URL
    private let lock = NSLock()

    package static var standardDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-captures", isDirectory: true) }

    package init(directory: URL = DesktopCaptureFiles.standardDirectory) {
        self.directory = directory
    }

    /// Lowercase letters, digits and hyphens, at most 30 characters. "capture" when nothing is left.
    package static func sanitized(_ label: String) -> String {
        var out = ""
        var lastHyphen = true
        for scalar in label.lowercased().unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.unicodeScalars.append(scalar)
                lastHyphen = false
            } else if !lastHyphen {
                out.append("-")
                lastHyphen = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        out = String(out.prefix(30))
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "capture" : out
    }

    /// Writes the picture as `capture-<yyyyMMdd-HHmmss>-<label>.png` and returns its path. A second file in the same second gets a number.
    package func write(_ data: Data, label: String, at date: Date = Date()) throws -> URL {
        let url = try reserve(label: label, extension: "png", at: date)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The path of the next file, `capture-<yyyyMMdd-HHmmss>-<label>.<extension>`, with its folder made. Nothing is written yet.
    package func reserve(label: String, extension ext: String, at date: Date = Date()) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "capture-\(formatter.string(from: date))-\(Self.sanitized(label))"
        var url = directory.appendingPathComponent(base + "." + ext)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base)-\(number).\(ext)")
            number += 1
        }
        return url
    }

    /// The files now, oldest name first.
    package func list() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("capture-") && ($0.hasSuffix(".png") || $0.hasSuffix(".mp4")) }.sorted().map { directory.appendingPathComponent($0) }
    }

    /// Deletes every capture file.
    package func deleteAll() {
        for url in list() { try? FileManager.default.removeItem(at: url) }
    }

    /// Deletes what an earlier run left, at launch.
    package func sweepLeftovers() { deleteAll() }
}
