import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import IronPetCore
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The pictures of the display for the helper's model. One `SCStream` runs while a task runs and keeps the newest complete frame; a
/// still screen delivers no frames, so it costs next to nothing, and the handler only keeps a reference. `take` turns the newest frame into
/// a JPEG with the blanked areas painted black, and falls back to a one-shot capture when the stream has no frame in time. The stream
/// leaves out ironpet's own windows. `DesktopScreenFeedPolicy` decides when it starts and stops.
package final class LiveScreenFeed: NSObject, DesktopScreenFeed, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let log = Log(subsystem: "com.ironpet", category: "desktop-agent")
    /// How long a take waits for the first frame of the stream before it uses a one-shot capture.
    package static let firstFrameWait: TimeInterval = 0.3

    private let queue = DispatchQueue(label: "ironpet.screenfeed")
    private let lock = NSLock()
    private var policy = DesktopScreenFeedPolicy()
    private var stream: SCStream?
    private var streamDisplay: CGDirectDisplayID?
    private var frame: CVPixelBuffer?
    private var frameDisplay: CGDirectDisplayID?
    /// The wall-clock time the newest frame arrived (part AM): a picture taken after an action must be newer than the action.
    private var frameAt = Date.distantPast
    private var frameArrived = DispatchSemaphore(value: 0)
    private var starting = false
    private var loggedOneShot = false

    package var granted: Bool { CGPreflightScreenCaptureAccess() }

    // MARK: Task start and end

    package func taskStarted() {
        let action = locked { policy.taskStarted(granted: granted) }
        apply(action)
    }

    package func taskEnded() {
        let action = locked { policy.taskEnded() }
        apply(action)
    }

    /// Desktop mode turned off: two stream errors no longer count.
    package func modeTurnedOff() { locked { policy.modeTurnedOff() } }

    private func apply(_ action: DesktopScreenFeedPolicy.Action) {
        switch action {
        case .none: break
        case .start(let display): start(display: display.map { CGDirectDisplayID($0) } ?? CGMainDisplayID())
        case .stop: stop()
        case .changeDisplay(let display): change(to: CGDirectDisplayID(display))
        }
    }

    // MARK: Stream

    private func start(display id: CGDirectDisplayID) {
        let proceed: Bool = locked {
            guard !starting, stream == nil else { return false }
            starting = true
            return true
        }
        guard proceed else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            defer { self.locked { self.starting = false } }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
                self.locked { self.policy.streamFailed(at: Date()) }
                return
            }
            let stream = SCStream(filter: Self.filter(display: display, content: content), configuration: self.configuration(for: display), delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                try await stream.startCapture()
                GraphicsFootprint.mark("capture.screen-feed.start")
                // The task may have ended while the stream was starting: `stop` found no stream then, so this one must not outlive it.
                let wanted = self.locked { () -> Bool in
                    guard self.policy.streaming else { return false }
                    self.stream = stream
                    self.streamDisplay = display.displayID
                    return true
                }
                if !wanted { try? await stream.stopCapture() }
            } catch {
                Self.log.notice("The screen stream did not start: \(error.localizedDescription)")
                self.locked { self.policy.streamFailed(at: Date()) }
            }
        }
    }

    private func change(to id: CGDirectDisplayID) {
        guard let stream = locked({ self.stream }) else { return }
        Task.detached { [weak self] in
            guard let self, let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == id }) else { return }
            self.locked {
                self.frame = nil
                self.frameDisplay = nil
                self.streamDisplay = display.displayID
            }
            try? await stream.updateConfiguration(self.configuration(for: display))
            try? await stream.updateContentFilter(Self.filter(display: display, content: content))
        }
    }

    private func stop() {
        let old: SCStream? = locked {
            defer {
                stream = nil
                streamDisplay = nil
                frame = nil
                frameDisplay = nil
            }
            return stream
        }
        guard let old else { return }
        Task.detached {
            try? await old.stopCapture()
            GraphicsFootprint.mark("capture.screen-feed.stop")
        }
    }

    private static func filter(display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let own = Bundle.main.bundleIdentifier
        // The desktop app draws the flame, the card and the ink for this server, and none of it is part of a picture.
        let apps = content.applications.filter { $0.bundleIdentifier == own || DesktopOverlayWindows.isDesktopApp(bundleId: $0.bundleIdentifier) }
        return SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
    }

    /// The image limit the stream is sized for, set by the service before it takes a picture.
    private var pictureLimit = DesktopImageLimits.claudeStandard
    private var pictureTiles = true

    package func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) {
        let changed: Bool = locked {
            defer { pictureLimit = limit; pictureTiles = tiles }
            return pictureLimit != limit || pictureTiles != tiles
        }
        // A running stream follows the new size; a frame is always drawn at the size a picture is asked for in any case.
        if changed, let display = locked({ streamDisplay }), locked({ stream }) != nil { change(to: display) }
    }

    private func configuration(for display: SCDisplay) -> SCStreamConfiguration {
        let bounds = CGDisplayBounds(display.displayID)
        let (limit, tiles) = locked { (pictureLimit, pictureTiles) }
        let size = DesktopPictureMap.pictureSize(display: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), limit: limit, tiles: tiles)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.showsCursor = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        return configuration
    }

    package func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = DesktopFrameCheck.StreamStatus(rawValue: raw),
              DesktopFrameCheck.accept(status: status) else { return }
        // The stream recycles its buffers, so the frame is copied out of the pool now instead of being kept for later.
        guard let owned = Self.copy(of: buffer) else { return }
        locked {
            frame = owned
            frameDisplay = streamDisplay
            frameAt = Date()
        }
        frameArrived.signal()
    }

    package func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.notice("The screen stream stopped: \(error.localizedDescription)")
        let action: DesktopScreenFeedPolicy.Action = locked {
            self.stream = nil
            frame = nil
            policy.streamFailed(at: Date())
            if policy.oneShotOnly, !loggedOneShot {
                loggedOneShot = true
                Self.log.notice("The screen stream failed twice within a minute, so pictures come from one-shot captures until desktop mode turns off.")
            }
            return .none
        }
        apply(action)
    }

    // MARK: Pictures

    /// The covering ironpet windows of the picture being taken, drawn as grey boxes. Set by the service on its own queue just before
    /// it takes pictures.
    private var covered: [DesktopCoveredBox] = []
    package func setCovered(_ boxes: [DesktopCoveredBox]) { locked { covered = boxes } }
    private var coveredNow: [DesktopCoveredBox] { locked { covered } }

    package func take(display: UInt32, width: Int, height: Int, blanking: [DesktopRect]) -> DesktopPicture? {
        let id = CGDirectDisplayID(display)
        let decision = locked { () -> (DesktopScreenFeedPolicy.Take, DesktopScreenFeedPolicy.Action)? in
            guard let taken = policy.take(display: display, granted: granted) else { return nil }
            return taken
        }
        guard let decision else { return nil }
        var restart = DesktopScreenFeedPolicy.Action.none
        if decision.0 == .stream { restart = .none } else { restart = locked { policy.restartIfNeeded(granted: granted) } }
        apply(decision.1)
        apply(restart)
        var image: CGImage?
        if decision.0 == .stream { image = streamImage(display: id, width: width, height: height) }
        if image == nil { image = ScreenOCR.screenshot(ofDisplay: id, size: (width, height), showsCursor: true) }
        guard let image, let data = Self.jpeg(of: image, width: width, height: height, blanking: blanking, covered: coveredNow) else { return nil }
        return DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height)
    }

    package func takeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], source: DesktopFrameSource) -> DesktopFrameShot? {
        guard granted else { return nil }
        let id = CGDirectDisplayID(display)
        var image: CGImage?
        switch source {
        case .stream:
            let decision = locked { policy.take(display: display, granted: granted) }
            guard let decision else { return nil }
            if decision.0 == .stream { image = streamImage(display: id, width: width, height: height) } else {
                let restart = locked { policy.restartIfNeeded(granted: granted) }
                apply(restart)
            }
            apply(decision.1)
            if image == nil { image = ScreenOCR.screenshot(ofDisplay: id, size: (width, height), showsCursor: true) }
        case .oneShot:
            image = ScreenOCR.screenshot(ofDisplay: id, size: (width, height), showsCursor: true)
        }
        guard let image, let painted = Self.paint(image, width: width, height: height, blanking: blanking, covered: coveredNow),
              let data = Self.encode(painted) else { return nil }
        return DesktopFrameShot(picture: DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height),
                                print: LiveDesktopAX.pixelGrid(from: painted))
    }

    /// A one-shot capture of the display with the picture of the front window drawn over its place, then the blanking painted.
    package func composeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], window png: Data, at window: DesktopRect) -> DesktopFrameShot? {
        guard granted, let base = ScreenOCR.screenshot(ofDisplay: CGDirectDisplayID(display), size: (width, height), showsCursor: true),
              let source = CGImageSourceCreateWithData(png as CFData, nil), let overlay = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let painted = Self.paint(base, width: width, height: height, blanking: blanking, overlay: (overlay, window), covered: coveredNow),
              let data = Self.encode(painted) else { return nil }
        return DesktopFrameShot(picture: DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height),
                                print: LiveDesktopAX.pixelGrid(from: painted))
    }

    package func takeRegion(display: UInt32, rect: DesktopRect, longEdge: Int, blanking: [DesktopRect]) -> DesktopPicture? {
        guard granted else { return nil }
        let id = CGDirectDisplayID(display)
        let bounds = CGDisplayBounds(id)
        guard let full = ScreenOCR.screenshot(ofDisplay: id) else { return nil }
        let scaleX = Double(full.width) / bounds.width, scaleY = Double(full.height) / bounds.height
        let crop = CGRect(x: (rect.x - bounds.minX) * scaleX, y: (rect.y - bounds.minY) * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
            .integral.intersection(CGRect(x: 0, y: 0, width: full.width, height: full.height))
        guard crop.width >= 1, crop.height >= 1, let part = full.cropping(to: crop) else { return nil }
        let factor = min(1, Double(longEdge) / Double(max(part.width, part.height)))
        let width = max(1, Int((Double(part.width) * factor).rounded())), height = max(1, Int((Double(part.height) * factor).rounded()))
        // Blanking rects are global points; they become pixels of the cropped, scaled picture.
        let sx = Double(width) / rect.width, sy = Double(height) / rect.height
        let rects = blanking.compactMap { area -> DesktopRect? in
            let left = max(0, (area.x - rect.x) * sx), top = max(0, (area.y - rect.y) * sy)
            let right = min(Double(width), (area.x + area.width - rect.x) * sx), bottom = min(Double(height), (area.y + area.height - rect.y) * sy)
            return right > left && bottom > top ? DesktopRect(x: left, y: top, width: right - left, height: bottom - top) : nil
        }
        guard let data = Self.jpeg(of: part, width: width, height: height, blanking: rects) else { return nil }
        return DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height)
    }

    /// The tiles of one whole picture, each a crop of its pixels, encoded like the picture.
    package func cut(_ picture: DesktopPicture, into tiles: [DesktopPictureTile]) -> [DesktopPicture]? {
        guard let source = CGImageSourceCreateWithData(picture.data as CFData, nil), let whole = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var out: [DesktopPicture] = []
        for tile in tiles {
            let rect = CGRect(x: tile.x, y: tile.y, width: tile.width, height: tile.height)
            guard rect.maxX <= CGFloat(whole.width), rect.maxY <= CGFloat(whole.height), let part = whole.cropping(to: rect),
                  let data = Self.encode(part) else { return nil }
            out.append(DesktopPicture(data: data, mediaType: "image/jpeg", width: tile.width, height: tile.height))
        }
        return out
    }

    /// The pixels of `rect` (global points) as they are now, at the display's own resolution, by a one-shot capture. They are compared with
    /// another crop and dropped: never shown, sent or saved.
    package func takeCrop(display: UInt32, rect: DesktopRect) -> DesktopCrop? {
        guard granted else { return nil }
        let id = CGDirectDisplayID(display)
        let bounds = CGDisplayBounds(id)
        guard let full = ScreenOCR.screenshot(ofDisplay: id), bounds.width > 0, bounds.height > 0 else { return nil }
        let capturedAt = Date()
        let scaleX = Double(full.width) / bounds.width, scaleY = Double(full.height) / bounds.height
        let crop = CGRect(x: (rect.x - bounds.minX) * scaleX, y: (rect.y - bounds.minY) * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
            .integral.intersection(CGRect(x: 0, y: 0, width: full.width, height: full.height))
        guard crop.width >= 1, crop.height >= 1, let part = full.cropping(to: crop) else { return nil }
        let width = part.width, height = part.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // The rect the pixels cover, in points, after the rounding to whole pixels.
        let covered = DesktopRect(x: bounds.minX + crop.minX / scaleX, y: bounds.minY + crop.minY / scaleY, width: crop.width / scaleX, height: crop.height / scaleY)
        return DesktopCrop(rect: covered, width: width, height: height, pixels: pixels, capturedAt: capturedAt)
    }

    /// When the newest frame of the display arrived from the stream, on the wall clock. The stream copies a frame out of its pool the
    /// moment it is delivered, so the arrival is the capture time to within one frame interval (100 ms).
    package func newestFrameTime(display: UInt32) -> Date? {
        locked { frameDisplay == CGDirectDisplayID(display) && frame != nil ? frameAt : nil }
    }

    package func latestPrint(display: UInt32) -> DesktopPixelPrint? {
        let buffer: CVPixelBuffer? = locked { frameDisplay == CGDirectDisplayID(display) ? frame : nil }
        guard let buffer, let image = Self.cgImage(of: buffer) else { return nil }
        return LiveDesktopAX.pixelGrid(from: image)
    }

    private func streamImage(display id: CGDirectDisplayID, width: Int, height: Int) -> CGImage? {
        func newest() -> CVPixelBuffer? { locked { frameDisplay == id ? frame : nil } }
        var buffer = newest()
        if buffer == nil {
            // The first picture of a task waits a moment for the first frame of the stream.
            _ = frameArrived.wait(timeout: .now() + Self.firstFrameWait)
            buffer = newest()
        }
        return buffer.flatMap { Self.cgImage(of: $0) }
    }

    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    private static func cgImage(of buffer: CVPixelBuffer) -> CGImage? {
        context.createCGImage(CIImage(cvPixelBuffer: buffer), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
    }

    /// The image at `width` x `height` with `blanking` (pixel rects, top-left origin) painted black, as a JPEG at quality 0.85.
    package static func jpeg(of image: CGImage, width: Int, height: Int, blanking: [DesktopRect], covered: [DesktopCoveredBox] = []) -> Data? {
        paint(image, width: width, height: height, blanking: blanking, covered: covered).flatMap(encode)
    }

    /// Draws into an opaque context, so a frame with alpha 0 cannot come out black.
    /// `overlay` is a picture of one window drawn into a pixel rect (top-left origin) before the blanking is painted.
    package static func paint(_ image: CGImage, width: Int, height: Int, blanking: [DesktopRect], overlay: (image: CGImage, rect: DesktopRect)? = nil,
                      covered: [DesktopCoveredBox] = []) -> CGImage? {
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let overlay {
            bitmap.draw(overlay.image, in: CGRect(x: overlay.rect.x, y: Double(height) - overlay.rect.y - overlay.rect.height,
                                                  width: overlay.rect.width, height: overlay.rect.height))
        }
        bitmap.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in blanking {
            bitmap.fill(CGRect(x: rect.x, y: Double(height) - rect.y - rect.height, width: rect.width, height: rect.height))
        }
        for box in covered { drawCovered(box, in: bitmap, height: height) }
        return bitmap.makeImage()
    }

    private static func color(_ hex: String) -> CGColor {
        let value = UInt32(hex, radix: 16) ?? 0
        return CGColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// A covering ironpet window: a solid mid-grey box with a darker 1 pt border and its name centred in white. It is not black and not
    /// a privacy blank, so a model reads it as a window in the way.
    package static func drawCovered(_ box: DesktopCoveredBox, in bitmap: CGContext, height: Int) {
        let rect = CGRect(x: box.x, y: Double(height) - box.y - box.height, width: box.width, height: box.height)
        bitmap.setFillColor(color(DesktopOwnWindows.fillHex))
        bitmap.fill(rect)
        bitmap.setStrokeColor(color(DesktopOwnWindows.borderHex))
        bitmap.setLineWidth(1)
        bitmap.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        let size = max(10, min(28, rect.height / 6))
        let attributes: [NSAttributedString.Key: Any] = [.font: CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil),
                                                         .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: box.name, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, [])
        guard bounds.width < rect.width else { return }
        bitmap.textPosition = CGPoint(x: rect.midX - bounds.width / 2 - bounds.minX, y: rect.midY - bounds.height / 2 - bounds.minY)
        CTLineDraw(line, bitmap)
    }

    package static func encode(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A copy of a stream frame that the pool cannot recycle.
    package static func copy(of source: CVPixelBuffer) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), CVPixelBufferGetPixelFormatType(source),
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out) == kCVReturnSuccess, let out else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(out, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(out) else { return nil }
        let rows = CVPixelBufferGetHeight(source)
        let fromStride = CVPixelBufferGetBytesPerRow(source), toStride = CVPixelBufferGetBytesPerRow(out)
        for row in 0..<rows {
            memcpy(to + row * toStride, from + row * fromStride, min(fromStride, toStride))
        }
        return out
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
