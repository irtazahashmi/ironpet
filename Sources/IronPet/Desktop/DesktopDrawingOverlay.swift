import AppKit
import IronPetCore

/// The `draw` tool's ink: one borderless panel per display, one window level under the avatar so the avatar flies over its own marks.
/// The panels ignore the mouse, never take focus and are left out of screenshots. They are hidden whenever nothing shows. Each panel has
/// its own layer-backed view at that display's scale, so marks are sharp on a mixed-scale setup.
@MainActor
final class DesktopInk {
    /// One window level under the avatar (`.screenSaver`).
    static let level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    static let collection: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    /// IronPet pink with a white halo under it, so the marks read on light and dark windows.
    static let ink = NSColor(srgbRed: 1, green: 28.0 / 255, blue: 117.0 / 255, alpha: 1)
    static let halo = NSColor.white.withAlphaComponent(0.85)

    static func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = level
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = collection
        return panel
    }

    @MainActor private final class Display {
        let panel: NSPanel
        let view = NSView()
        /// The display's frame in accessibility space (y down from the first display's top-left corner).
        let frame: DesktopRect
        let scale: CGFloat
        var container: CALayer?

        init(screen: NSScreen, mainHeight: CGFloat) {
            let f = screen.frame
            frame = DesktopRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height)
            scale = screen.backingScaleFactor
            panel = DesktopInk.makePanel(frame: f)
            view.frame = CGRect(origin: .zero, size: f.size)
            view.wantsLayer = true
            panel.contentView = view
        }
    }

    private var displays: [Display] = []
    private var teardown: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// True while marks are up and not yet fading out.
    private(set) var isShowing = false

    init() {
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() } // delivered on the main queue
        }
    }

    deinit { if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) } }

    /// Builds the panels again for the displays there are now. Marks drawn for the old layout are dropped at once.
    func rebuild() {
        dropNow()
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        displays = NSScreen.screens.map { Display(screen: $0, mainHeight: mainHeight) }
    }

    /// Shows the shapes (accessibility points) and the message. It replaces whatever shows, without a fade.
    func show(shapes: [DesktopDrawShape], message: String?, frontWindow: DesktopRect?) {
        if displays.isEmpty || displays.count != NSScreen.screens.count { rebuild() }
        dropNow()
        guard !displays.isEmpty else { return }
        let frames = displays.map(\.frame)
        let animated = !reduceMotion
        var buckets: [Int: [DesktopDrawShape]] = [:]
        for shape in shapes {
            guard let anchor = Self.anchor(of: shape), let index = DesktopInkDisplays.index(of: anchor, in: frames) else { continue }
            buckets[index, default: []].append(shape)
        }
        var messageIndex: Int?
        if message != nil {
            let center = frontWindow.map { DesktopPoint(x: $0.x + $0.width / 2, y: $0.y + $0.height / 2) } ?? DesktopPoint(x: frames[0].x + 1, y: frames[0].y + 1)
            messageIndex = DesktopInkDisplays.index(of: center, in: frames)
        }
        for (index, display) in displays.enumerated() {
            let mine = buckets[index] ?? []
            let text = messageIndex == index ? message : nil
            guard !mine.isEmpty || text != nil else { continue }
            let container = CALayer()
            container.frame = display.view.bounds
            display.view.layer?.addSublayer(container)
            display.container = container
            for shape in mine { Self.add(shape, to: container, display: display, animated: animated) }
            if let text { container.addSublayer(Self.messageLayer(text, in: display.view.bounds, scale: display.scale, animated: animated)) }
            display.panel.orderFrontRegardless()
        }
        isShowing = displays.contains { $0.container != nil }
    }

    /// Fades the marks out over `DesktopDraw.fadeOut`, then hides the panels. A second call while fading does nothing.
    func clear() {
        guard isShowing else { return }
        isShowing = false
        for display in displays {
            guard let container = display.container else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = container.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = DesktopDraw.fadeOut
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
            container.opacity = 0
            container.add(fade, forKey: "fade")
        }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dropNow() } }
        teardown = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DesktopDraw.fadeOut + 0.05, execute: work)
    }

    /// Removes every mark and hides the panels, with no fade.
    private func dropNow() {
        teardown?.cancel()
        teardown = nil
        isShowing = false
        for display in displays {
            display.container?.removeFromSuperlayer()
            display.container = nil
            display.panel.orderOut(nil)
        }
    }

    // MARK: Layers

    private static func anchor(of shape: DesktopDrawShape) -> DesktopPoint? {
        if let rect = shape.rect { return DesktopPoint(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2) }
        return shape.points.last
    }

    private static func add(_ shape: DesktopDrawShape, to root: CALayer, display: Display, animated: Bool) {
        let scale = display.scale
        let height = display.view.bounds.height
        func local(_ point: DesktopPoint) -> CGPoint { CGPoint(x: point.x - display.frame.x, y: height - (point.y - display.frame.y)) }
        func local(_ rect: DesktopRect) -> CGRect { CGRect(x: rect.x - display.frame.x, y: height - (rect.y - display.frame.y) - rect.height, width: rect.width, height: rect.height) }
        let rect = shape.rect.map { local($0) }
        let points = shape.points.map { local($0) }
        let path = CGMutablePath()
        var labelAt: CGPoint?
        switch shape.kind {
        case .highlight:
            guard let rect else { return }
            let fill = CAShapeLayer()
            fill.path = CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            fill.fillColor = ink.withAlphaComponent(0.3).cgColor
            fill.contentsScale = scale
            root.addSublayer(fill)
            if animated { fill.add(fadeIn(0.15), forKey: "in") }
            labelAt = CGPoint(x: rect.minX, y: rect.maxY + 6)
            if !shape.label.isEmpty, let labelAt { root.addSublayer(labelLayer(shape.label, at: labelAt, scale: scale, animated: animated)) }
            return
        case .step:
            guard let center = points.first else { return }
            root.addSublayer(badge(shape.number, at: center, scale: scale, animated: animated))
            if !shape.label.isEmpty { root.addSublayer(labelLayer(shape.label, at: CGPoint(x: center.x + 18, y: center.y - 12), scale: scale, animated: animated)) }
            return
        case .box:
            guard let rect else { return }
            path.addRoundedRect(in: rect, cornerWidth: 6, cornerHeight: 6)
            labelAt = CGPoint(x: rect.minX, y: rect.maxY + 6)
        case .circle:
            guard let rect else { return }
            // An ellipse that passes outside the corners of the area, so the circled thing is inside it.
            let grown = rect.insetBy(dx: -rect.width * 0.2, dy: -rect.height * 0.2)
            path.addEllipse(in: grown)
            labelAt = CGPoint(x: grown.minX, y: grown.maxY + 6)
        case .underline:
            guard let rect else { return }
            path.move(to: CGPoint(x: rect.minX, y: rect.minY - 2))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY - 2))
            labelAt = CGPoint(x: rect.minX, y: rect.minY - 26)
        case .arrow:
            guard points.count == 2 else { return }
            let from = points[0], to = points[1]
            path.move(to: from)
            path.addLine(to: to)
            let angle = atan2(to.y - from.y, to.x - from.x)
            for turn in [CGFloat.pi * 0.85, -CGFloat.pi * 0.85] {
                path.move(to: to)
                path.addLine(to: CGPoint(x: to.x + 16 * cos(angle + turn), y: to.y + 16 * sin(angle + turn)))
            }
            labelAt = CGPoint(x: from.x, y: from.y + 6)
        case .line:
            guard let first = points.first, points.count >= 2 else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            labelAt = CGPoint(x: first.x, y: first.y + 6)
        case .text:
            labelAt = points.first
        }
        if shape.kind != .text {
            for (width, color) in [(CGFloat(8), halo), (CGFloat(4), ink)] {
                let stroke = CAShapeLayer()
                stroke.path = path
                stroke.fillColor = nil
                stroke.strokeColor = color.cgColor
                stroke.lineWidth = width
                stroke.lineCap = .round
                stroke.lineJoin = .round
                stroke.contentsScale = scale
                root.addSublayer(stroke)
                if animated {
                    let grow = CABasicAnimation(keyPath: "strokeEnd")
                    grow.fromValue = 0
                    grow.toValue = 1
                    grow.duration = 0.35
                    grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    stroke.add(grow, forKey: "draw")
                }
            }
        }
        if !shape.label.isEmpty, let at = labelAt { root.addSublayer(labelLayer(shape.label, at: at, scale: scale, animated: animated)) }
    }

    private static func fadeIn(_ duration: CFTimeInterval, after delay: CFTimeInterval = 0) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.beginTime = delay == 0 ? 0 : CACurrentMediaTime() + delay
        fade.fillMode = .backwards
        fade.duration = duration
        return fade
    }

    /// A numbered circle: pink with a white edge, the number in white.
    private static func badge(_ number: Int, at center: CGPoint, scale: CGFloat, animated: Bool) -> CALayer {
        let size: CGFloat = 28
        let back = CALayer()
        back.frame = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
        back.backgroundColor = ink.cgColor
        back.cornerRadius = size / 2
        back.borderColor = halo.cgColor
        back.borderWidth = 2.5
        let text = CATextLayer()
        text.string = "\(number)"
        text.font = NSFont.systemFont(ofSize: 15, weight: .heavy)
        text.fontSize = 15
        text.foregroundColor = NSColor.white.cgColor
        text.alignmentMode = .center
        text.contentsScale = scale
        text.frame = CGRect(x: 0, y: 4, width: size, height: 20)
        back.addSublayer(text)
        if animated { back.add(fadeIn(0.15), forKey: "in") }
        return back
    }

    /// The big message: large white text on a dark pad with a pink edge, 70 % down the display. It holds `DesktopDraw.messageHold`
    /// seconds, then fades over `DesktopDraw.fadeOut`.
    private static func messageLayer(_ text: String, in bounds: CGRect, scale: CGFloat, animated: Bool) -> CALayer {
        let font = NSFont.systemFont(ofSize: 54, weight: .heavy)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let width = min(ceil(textSize.width) + 68, bounds.width - 40)
        let height = ceil(textSize.height) + 36
        let back = CALayer()
        back.frame = CGRect(x: bounds.midX - width / 2, y: bounds.height * 0.3 - height / 2, width: width, height: height)
        back.backgroundColor = NSColor(srgbRed: 15.0 / 255, green: 15.0 / 255, blue: 20.0 / 255, alpha: 0.78).cgColor
        back.cornerRadius = 22
        back.borderWidth = 3
        back.borderColor = ink.withAlphaComponent(0.55).cgColor
        let label = CATextLayer()
        label.string = text
        label.font = font
        label.fontSize = 54
        label.foregroundColor = NSColor.white.cgColor
        label.alignmentMode = .center
        label.truncationMode = .end
        label.contentsScale = scale
        label.frame = CGRect(x: 10, y: 18, width: width - 20, height: ceil(textSize.height))
        back.addSublayer(label)
        back.add(fadeIn(animated ? 0.2 : 0.01), forKey: "in")
        let out = CABasicAnimation(keyPath: "opacity")
        out.fromValue = 1
        out.toValue = 0
        out.beginTime = CACurrentMediaTime() + DesktopDraw.messageHold
        out.duration = DesktopDraw.fadeOut
        out.fillMode = .both
        out.isRemovedOnCompletion = false
        back.add(out, forKey: "out")
        return back
    }

    /// Short plain text on a dark chip. It never looks like a dialog: no buttons, no title.
    private static func labelLayer(_ text: String, at point: CGPoint, scale: CGFloat, animated: Bool) -> CALayer {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 16
        let back = CALayer()
        back.backgroundColor = NSColor(white: 0.08, alpha: 0.92).cgColor
        back.cornerRadius = 7
        back.frame = CGRect(x: point.x, y: point.y, width: width, height: 24)
        let label = CATextLayer()
        label.string = text
        label.font = font
        label.fontSize = 13
        label.foregroundColor = NSColor.white.cgColor
        label.contentsScale = scale
        label.alignmentMode = .center
        label.frame = CGRect(x: 0, y: 3, width: width, height: 18)
        back.addSublayer(label)
        if animated { back.add(fadeIn(0.15, after: 0.25), forKey: "in") }
        return back
    }
}
