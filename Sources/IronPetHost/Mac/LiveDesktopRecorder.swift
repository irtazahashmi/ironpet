import AppKit
import AVFoundation
import CoreMedia
import IronPetCore
import ScreenCaptureKit

/// Records the video of the `capture` tool: a ScreenCaptureKit stream written through `AVAssetWriter` as H.264, 30 frames a second, no sound
/// and no pointer. A window is its own stream, so another window on top never shows. A display leaves out ironpet's own windows
/// (`DesktopOverlayWindows.excluded`) and the windows the service refused.
package final class LiveDesktopRecorder: NSObject, DesktopRecorder, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "ironpet.recording.samples", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var output: URL?
    private var size = (width: 0, height: 0)
    private var firstTime: CMTime?
    private var firstFrame: DesktopCapturedImage?
    private var finishing = false
    private var failed = false
    /// Bumped by every start and cancel, so a start that outlived its 6 s wait sees it was abandoned and stops its own stream.
    private var generation = 0

    package func start(_ job: DesktopRecordingJob) -> Bool {
        guard CGPreflightScreenCaptureAccess() else { return false }
        let done = DispatchSemaphore(value: 0)
        let box = StartBox()
        lock.lock()
        generation += 1
        let mine = generation
        lock.unlock()
        Task.detached { [self] in
            defer { done.signal() }
            box.started = await begin(job, generation: mine)
        }
        guard done.wait(timeout: .now() + 6) == .success, box.started else {
            cancel()
            return false
        }
        return true
    }

    private final class StartBox: @unchecked Sendable { var started = false }

    private func begin(_ job: DesktopRecordingJob, generation mine: Int) async -> Bool {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return false }
        let filter: SCContentFilter
        switch job.source {
        case .window(let id, let pid):
            guard let window = content.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == pid && $0.frame.width > 1 }) else { return false }
            filter = SCContentFilter(desktopIndependentWindow: window)
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { return false }
            let ids = Set(Self.excludedWindowIDs(content.windows.map { (id: $0.windowID, pid: $0.owningApplication?.processID ?? -1, bundleId: $0.owningApplication?.bundleIdentifier) },
                                                 ownPid: ProcessInfo.processInfo.processIdentifier, refused: job.refusedWindows))
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { ids.contains($0.windowID) })
        }
        let rect = DesktopRecordingGeometry.sourceRect(of: job.plan)
        let target = DesktopRecordingGeometry.outputSize(crop: job.plan.crop, pointPixelScale: Double(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.width = target.width
        configuration.height = target.height
        configuration.sourceRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        configuration.scalesToFit = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(DesktopRecordingGeometry.framesPerSecond))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 5
        configuration.ignoreShadowsSingleWindow = true
        try? FileManager.default.removeItem(at: job.output)
        guard let writer = try? AVAssetWriter(outputURL: job.output, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: target.width, AVVideoHeightKey: target.height,
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        guard arm(writer: writer, input: input, output: job.output, size: target, generation: mine) else { writer.cancelWriting(); return false }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
            GraphicsFootprint.mark("capture.recorder.start")
        } catch { return false }
        guard keep(stream, generation: mine) else {
            stream.stopCapture { _ in }
            return false
        }
        return true
    }

    private func arm(writer: AVAssetWriter, input: AVAssetWriterInput, output: URL, size: (width: Int, height: Int), generation mine: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard mine == generation else { return false }
        self.writer = writer
        self.input = input
        self.output = output
        self.size = size
        firstTime = nil
        firstFrame = nil
        finishing = false
        failed = false
        return true
    }

    private func keep(_ stream: SCStream, generation mine: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard mine == generation else { return false }
        self.stream = stream
        return true
    }

    /// The window ids a display recording leaves out. ironpet's own windows come from `DesktopOverlayWindows.excluded`.
    package static func excludedWindowIDs(_ windows: [(id: UInt32, pid: Int32, bundleId: String?)], ownPid: Int32, refused: [UInt32]) -> [UInt32] {
        DesktopRecordingGeometry.excludedWindows(all: windows, ownPid: ownPid, refused: refused)
    }

    package static func excludedWindowIDs(_ windows: [(id: UInt32, pid: Int32)], ownPid: Int32, refused: [UInt32]) -> [UInt32] {
        DesktopRecordingGeometry.excludedWindows(all: windows, ownPid: ownPid, refused: refused)
    }

    package func stop() -> DesktopCapturedImage? {
        lock.lock()
        guard let writer, let input, !finishing else { lock.unlock(); return nil }
        finishing = true
        let stream = self.stream
        let start = firstTime
        let streamFailed = failed
        lock.unlock()
        halt(stream)
        // The recording lasts until now even when the screen stopped changing, so a still window gives a video of the asked length.
        guard let start, !streamFailed, writer.status == .writing else { writer.cancelWriting(); clear(); return nil }
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        writer.endSession(atSourceTime: CMTimeMaximum(end, start))
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        _ = done.wait(timeout: .now() + 8)
        let ok = writer.status == .completed
        lock.lock()
        let first = firstFrame
        lock.unlock()
        clear()
        return ok ? first : nil
    }

    package func cancel() {
        lock.lock()
        generation += 1
        finishing = true
        let stream = self.stream
        let writer = self.writer
        lock.unlock()
        halt(stream)
        writer?.cancelWriting()
        clear()
    }

    private func halt(_ stream: SCStream?) {
        guard let stream else { return }
        let done = DispatchSemaphore(value: 0)
        stream.stopCapture { _ in done.signal() }
        _ = done.wait(timeout: .now() + 3)
        GraphicsFootprint.mark("capture.recorder.stop")
    }

    private func clear() {
        lock.lock()
        stream = nil
        writer = nil
        input = nil
        output = nil
        lock.unlock()
    }

    // MARK: SCStreamOutput

    package func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isComplete(sampleBuffer) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !finishing, let writer, let input, writer.status == .writing else { return }
        let time = sampleBuffer.presentationTimeStamp
        if firstTime == nil {
            firstTime = time
            writer.startSession(atSourceTime: time)
            firstFrame = Self.firstFrame(of: sampleBuffer, size: size)
        }
        if input.isReadyForMoreMediaData { input.append(sampleBuffer) }
    }

    package func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        failed = true
        lock.unlock()
    }

    private static func isComplete(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    /// The first frame as a PNG and the 800 pixel copy, with no cropping: the stream already cut it.
    private static func firstFrame(of buffer: CMSampleBuffer, size: (width: Int, height: Int)) -> DesktopCapturedImage? {
        guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return nil }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let cg = GraphicsFootprint.trackSync("capture.first-frame", { CIContext().createCGImage(image, from: image.extent) }) else { return nil }
        let whole = DesktopRect(x: 0, y: 0, width: Double(cg.width), height: Double(cg.height))
        return DesktopImageCrop.make(cg, plan: DesktopCapturePlan(frame: whole, crop: whole))
    }
}
