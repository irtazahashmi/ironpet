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
final class LiveScreenFeed: NSObject, DesktopScreenFeed, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let log = Log(subsystem: "com.ironpet", category: "desktop-agent")
    /// How long a take waits for the first frame of the stream before it uses a one-shot capture.
    static let firstFrameWait: TimeInterval = 0.3

    private let queue = DispatchQueue(label: "ironpet.screenfeed")
    private let lock = NSLock()
    private var policy = DesktopScreenFeedPolicy()
    private var stream: SCStream?
    private var streamDisplay: CGDirectDisplayID?
    private var frame: CVPixelBuffer?
    private var frameDisplay: CGDirectDisplayID?
    private var frameArrived = DispatchSemaphore(value: 0)
    private var starting = false
    private var loggedOneShot = false

    var granted: Bool { CGPreflightScreenCaptureAccess() }

    // MARK: Task start and end

    func taskStarted() {
        let action = locked { policy.taskStarted(granted: granted) }
        apply(action)
    }

    func taskEnded() {
        let action = locked { policy.taskEnded() }
        apply(action)
    }

    /// Desktop mode turned off: two stream errors no longer count.
    func modeTurnedOff() { locked { policy.modeTurnedOff() } }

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
            let stream = SCStream(filter: Self.filter(display: display, content: content), configuration: Self.configuration(for: display), delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                try await stream.startCapture()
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
            try? await stream.updateConfiguration(Self.configuration(for: display))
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
        Task.detached { try? await old.stopCapture() }
    }

    private static func filter(display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let own = Bundle.main.bundleIdentifier
        let apps = content.applications.filter { $0.bundleIdentifier == own }
        return SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
    }

    private static func configuration(for display: SCDisplay) -> SCStreamConfiguration {
        let bounds = CGDisplayBounds(display.displayID)
        let size = DesktopPictureMap.pictureSize(display: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.showsCursor = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        return configuration
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        locked {
            frame = buffer
            frameDisplay = streamDisplay
        }
        frameArrived.signal()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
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

    func take(display: UInt32, width: Int, height: Int, blanking: [DesktopRect]) -> DesktopPicture? {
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
        guard let image, let data = Self.jpeg(of: image, width: width, height: height, blanking: blanking) else { return nil }
        return DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height)
    }

    func takeRegion(display: UInt32, rect: DesktopRect, longEdge: Int, blanking: [DesktopRect]) -> DesktopPicture? {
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

    func latestPrint(display: UInt32) -> DesktopPixelPrint? {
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
    static func jpeg(of image: CGImage, width: Int, height: Int, blanking: [DesktopRect]) -> Data? {
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in blanking {
            bitmap.fill(CGRect(x: rect.x, y: Double(height) - rect.y - rect.height, width: rect.width, height: rect.height))
        }
        guard let painted = bitmap.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, painted, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
