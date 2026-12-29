import AppKit
import CoreGraphics
import IronPetKit
import IronPetMacServer

/// Whether Screen Recording is on, asked without a prompt.
package struct SystemScreenRecordingPermission: ScreenRecordingPermission {
    package init() {}

    package var isGranted: Bool { CGPreflightScreenCaptureAccess() }
}

/// Finds the participant tile Zoom outlines in green. It captures the Zoom meeting window with the capture path the window tools
/// already use, reads edge pixels from the picture in memory, and drops the picture. Nothing is written to a file or sent anywhere.
package struct ZoomSpeakerFrameReader {
    package init() {}

    /// The picture is refused above this many pixels, so a huge window cannot spend memory on a one-second sample.
    private static let maxPixels = 40_000_000

    /// The name of the framed tile, or nil. Blocks the calling thread, so it must not be the main one.
    package func framedTile(in roster: CallRoster) -> String? {
        guard let window = roster.windowFrame,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: ZoomRosterParser.bundleID).first, !app.isTerminated,
              let id = Self.windowID(ownedBy: app.processIdentifier, matching: window),
              let image = ScreenOCR.screenshot(ofWindow: id, ownedBy: app.processIdentifier),
              let pixels = Self.pixels(of: image) else { return nil }
        return SpeakerFrameDetector.framedTile(in: pixels, window: window, tiles: roster.tiles)
    }

    /// The meeting window among the process's windows: the on-screen one whose rectangle is the one Accessibility reported.
    package static func windowID(ownedBy pid: pid_t, matching frame: CallFrame) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let matches = list.compactMap { info -> CGWindowID? in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == pid, (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Double],
                  abs((bounds["X"] ?? .nan) - frame.x) <= 2, abs((bounds["Y"] ?? .nan) - frame.y) <= 2,
                  abs((bounds["Width"] ?? .nan) - frame.width) <= 2, abs((bounds["Height"] ?? .nan) - frame.height) <= 2,
                  let id = info[kCGWindowNumber as String] as? Int else { return nil }
            return CGWindowID(id)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func pixels(of image: CGImage) -> RGBAPixels? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width * height <= maxPixels else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? RGBAPixels(width: width, height: height, bytes: bytes) : nil
    }
}
