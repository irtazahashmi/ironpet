import AppKit
import ApplicationServices
import CoreGraphics
import IronPetCore

/// The real pointer for the probe: events from the source of the variant, posted to the HID tap, each tagged with ironpet's own marker.
/// This is a small copy of what the app's `LiveSystemPointer` does, because the probe cannot import the app target.
final class ProbePointer: DesktopPointerDriver {
    private let source: CGEventSource?

    init(_ kind: DesktopDragVariant.Source) {
        switch kind {
        case .privateState:
            let source = CGEventSource(stateID: .privateState)
            source?.localEventsSuppressionInterval = 0
            self.source = source
        case .combinedSession:
            self.source = CGEventSource(stateID: .combinedSessionState)
        }
    }

    func location() -> DesktopPoint? { CGEvent(source: nil).map { DesktopPoint(x: $0.location.x, y: $0.location.y) } }

    static func cgEvent(for event: DesktopMouseEvent, source: CGEventSource?) -> CGEvent? {
        let type: CGEventType
        switch (event.phase, event.button) {
        case (.move, _): type = .mouseMoved
        case (.drag, .left): type = .leftMouseDragged
        case (.drag, .right): type = .rightMouseDragged
        case (.down, .left): type = .leftMouseDown
        case (.up, .left): type = .leftMouseUp
        case (.down, .right): type = .rightMouseDown
        case (.up, .right): type = .rightMouseUp
        }
        let button: CGMouseButton = event.button == .right ? .right : .left
        guard let cg = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: event.point.x, y: event.point.y), mouseButton: button) else { return nil }
        cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
        if event.phase != .move { cg.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickState)) }
        cg.setIntegerValueField(.mouseEventDeltaX, value: Int64(event.deltaX.rounded()))
        cg.setIntegerValueField(.mouseEventDeltaY, value: Int64(event.deltaY.rounded()))
        return cg
    }

    func post(_ event: DesktopMouseEvent) -> Bool {
        guard let cg = Self.cgEvent(for: event, source: source) else { return false }
        cg.post(tap: .cghidEventTap)
        return true
    }

    func scroll(_ event: DesktopScrollEvent) -> Bool { false }

    func warp(to point: DesktopPoint) {
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: point.y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func pause(_ seconds: TimeInterval) { if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } }

    func display(at point: DesktopPoint) -> DesktopDisplay? { nil }
}

/// Pictures of the screen, for comparing and for saving.
enum ProbeScreen {
    /// The display that holds `point`, as its id and its bounds in points.
    static func display(at point: DesktopPoint) -> (id: CGDirectDisplayID, bounds: CGRect)? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: point.x, y: point.y), 1, &id, &count) == .success, count > 0 else { return nil }
        return (id, CGDisplayBounds(id))
    }

    /// The pixels of `rect` (global points) at the display's own resolution. `CGDisplayCreateImage` is the one capture call that needs
    /// no stream and no run loop; it is deprecated on macOS 15 but still works, and the probe is a throwaway tool.
    @available(macOS, deprecated: 15.0)
    static func image(of rect: DesktopRect, on display: (id: CGDirectDisplayID, bounds: CGRect)) -> CGImage? {
        let local = CGRect(x: rect.x - display.bounds.minX, y: rect.y - display.bounds.minY, width: rect.width, height: rect.height)
            .intersection(CGRect(origin: .zero, size: display.bounds.size))
        guard !local.isNull, local.width >= 1, local.height >= 1 else { return nil }
        return CGDisplayCreateImage(display.id, rect: local)
    }

    /// RGBA bytes of an image, row 0 at the top: what `DesktopCrop` compares.
    static func crop(from image: CGImage, rect: DesktopRect, at date: Date) -> DesktopCrop? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return DesktopCrop(rect: rect, width: width, height: height, pixels: pixels, capturedAt: date)
    }

    static func png(_ image: CGImage) -> Data? { NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) }
}

enum ProbeAX {
    /// AXPress on the element under the point. False when there is none or it refused.
    static func press(at point: DesktopPoint) -> Bool {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success, let element else { return false }
        return AXUIElementPerformAction(element, "AXPress" as CFString) == .success
    }
}
