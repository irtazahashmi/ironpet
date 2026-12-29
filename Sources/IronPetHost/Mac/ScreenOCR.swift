import AppKit
import IronPetCore
import ScreenCaptureKit
import Vision

/// Reads the text of a window's screenshot on this Mac with Apple Vision. The image lives in memory only: it is never written to a file,
/// and it is dropped when the function returns.
package enum ScreenOCR {
    /// Lines of text in an image, top to bottom and then left to right.
    package static func recognize(_ image: CGImage) -> [String]? {
        GraphicsFootprint.trackSync("ocr.recognize") { recognizeUntracked(image) }
    }

    private static func recognizeUntracked(_ image: CGImage) -> [String]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Names are not dictionary words, and correction would turn a surname into dictionary words.
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        var lines: [(top: Double, left: Double, text: String)] = []
        for observation in request.results ?? [] {
            guard let best = observation.topCandidates(1).first else { continue }
            let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let box = observation.boundingBox
            lines.append((1 - (box.origin.y + box.size.height), box.origin.x, text))
        }
        lines.sort { abs($0.top - $1.top) < 0.02 ? $0.left < $1.left : $0.top < $1.top }
        return lines.map(\.text)
    }

    private static let problemLock = NSLock()
    private static var problem: String?

    /// Why the last window or display picture failed, in a few words, or nil when it worked. The window tools put it in their error, so
    /// the log says which step failed.
    package static var lastProblem: String? {
        problemLock.lock(); defer { problemLock.unlock() }
        return problem
    }

    private static func setProblem(_ text: String?) {
        problemLock.lock(); problem = text; problemLock.unlock()
    }

    /// A screenshot of the window `id`, which must belong to `pid`, taken without writing a file. Blocks the calling thread, so it must not be the main one.
    package static func screenshot(ofWindow id: CGWindowID, ownedBy pid: pid_t, timeout: TimeInterval = 3) -> CGImage? {
        GraphicsFootprint.trackSync("capture.window") { screenshotUntracked(ofWindow: id, ownedBy: pid, timeout: timeout) }
    }

    private static func screenshotUntracked(ofWindow id: CGWindowID, ownedBy pid: pid_t, timeout: TimeInterval) -> CGImage? {
        setProblem(nil)
        guard CGPreflightScreenCaptureAccess() else { setProblem("Screen Recording access is off"); return nil }
        let done = DispatchSemaphore(value: 0)
        let box = ImageBox()
        Task.detached {
            defer { done.signal() }
            // A window that another window covers, or that is not on this Space, is missing from the on-screen list on some systems, so
            // the full list is tried when the first one lacks it.
            var found: SCWindow?
            for onScreenOnly in [true, false] {
                guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly) else {
                    setProblem("the system would not list the windows it can capture")
                    return
                }
                found = content.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == pid && $0.frame.width > 1 })
                if found != nil { break }
            }
            guard let window = found else { setProblem("the system does not list this window for capture (it may be minimised, on another Space or closed)"); return }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            // The window's own size in points times the display's pixels per point. A fixed 2 drew the window in the top-left quarter
            // of the picture on a display with scale 1.
            // An empty contentRect would ask for a 1 by 1 picture, so the window's own frame stands in.
            let rect = filter.contentRect.width > 1 && filter.contentRect.height > 1 ? filter.contentRect : window.frame
            let size = DesktopShotFill.pixelSize(contentWidth: Double(rect.width), contentHeight: Double(rect.height),
                                                 pointPixelScale: Double(filter.pointPixelScale))
            let configuration = SCStreamConfiguration()
            configuration.width = size.width
            configuration.height = size.height
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true // the picture is the window's frame, so a pixel maps to a point
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
                setProblem("the capture call failed")
                return
            }
            guard DesktopShotFill.sizeMatches(expected: size, actual: (image.width, image.height)) else {
                setProblem("the picture is \(image.width) by \(image.height) pixels and the window needs \(size.width) by \(size.height), so its pixels would sit at the wrong place")
                return
            }
            guard filled(image) else { setProblem("the window is only partly drawn, so the picture would put pixels at the wrong place"); return }
            box.image = image
        }
        guard done.wait(timeout: .now() + timeout) == .success else { setProblem("the capture took more than \(Int(timeout)) seconds"); return nil }
        return box.image
    }

    /// Whether the window fills the picture. A picture with blank margins would put every pixel at the wrong point, so it is refused.
    package static func filled(_ image: CGImage) -> Bool {
        let side = 16
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return true }
        return DesktopShotFill.fills { column, row in bytes[(row * side + column) * 4 + 3] >= 128 }
    }

    /// This app's own windows (the pet, the capsule, the agent's flame and outline) are never part of a picture of a display.
    private static func ownOverlayWindows(in content: SCShareableContent) -> [SCWindow] {
        let ids = Set(DesktopOverlayWindows.excluded(windows: content.windows.map { (id: $0.windowID, pid: $0.owningApplication?.processID ?? -1, bundleId: $0.owningApplication?.bundleIdentifier) },
                                                      ownPid: ProcessInfo.processInfo.processIdentifier))
        return content.windows.filter { ids.contains($0.windowID) }
    }

    /// A screenshot of display `id`, taken without writing a file. Blocks the calling thread, so it must not be the main one.
    /// With `size`, the picture has that many pixels (the system scales it); `showsCursor` draws the pointer into it.
    package static func screenshot(ofDisplay id: CGDirectDisplayID, timeout: TimeInterval = 4, size: (width: Int, height: Int)? = nil,
                           showsCursor: Bool = false) -> CGImage? {
        GraphicsFootprint.trackSync("capture.display") { screenshotUntracked(ofDisplay: id, timeout: timeout, size: size, showsCursor: showsCursor) }
    }

    private static func screenshotUntracked(ofDisplay id: CGDirectDisplayID, timeout: TimeInterval, size: (width: Int, height: Int)?,
                                            showsCursor: Bool) -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let done = DispatchSemaphore(value: 0)
        let box = ImageBox()
        let fixed = size
        Task.detached {
            defer { done.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == id }) else { return }
            let configuration = SCStreamConfiguration()
            let filter = SCContentFilter(display: display, excludingWindows: ownOverlayWindows(in: content))
            // The display's size in points times its pixels per point: native pixels on Retina and the plain size at scale 1.
            let rect = filter.contentRect.width > 1 && filter.contentRect.height > 1 ? filter.contentRect : CGRect(x: 0, y: 0, width: display.width, height: display.height)
            let size = DesktopShotFill.pixelSize(contentWidth: Double(rect.width), contentHeight: Double(rect.height),
                                                 pointPixelScale: Double(filter.pointPixelScale))
            configuration.width = fixed?.width ?? size.width
            configuration.height = fixed?.height ?? size.height
            configuration.showsCursor = showsCursor
            box.image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.image
    }

    private final class ImageBox: @unchecked Sendable { var image: CGImage? }

    /// The text of window `id`: screenshot, recognize, drop the image.
    package static func recognizeWindow(id: CGWindowID, ownedBy pid: pid_t) -> [String]? {
        guard let image = screenshot(ofWindow: id, ownedBy: pid) else { return nil }
        return recognize(image)
    }
}
