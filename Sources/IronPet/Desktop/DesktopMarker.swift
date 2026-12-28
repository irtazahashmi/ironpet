import AppKit
import IronPetCore
import IronPetMacServer

/// The outline and the label of the "Lantern" look. The flame itself is the avatar panel (`DesktopFlamePosition`), so this overlay draws none.
/// One borderless panel over all displays draws them: it ignores the mouse, never takes focus, is left out of screenshots and capture,
/// and is hidden (no timers, no display link) whenever nothing is shown.
@MainActor
final class DesktopMarker {
    private(set) var panel: NSPanel?
    let canvas = DesktopOverlayCanvas()
    private var origin = CGPoint.zero
    private var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// True while an outline is showing.
    private(set) var lanternShown = false
    /// The one label under the flame (`DesktopStatusLabel`). Nil hides it.
    private var statusText: String?
    /// Told with the text each time the label is drawn, and with nil when it is taken down. A label that cannot be drawn yet says nothing.
    var onStatusDrawn: ((String?) -> Void)?
    /// Where the label was last drawn, in the canvas's coordinates.
    private(set) var statusFrame: CGRect?
    /// Where the label was last drawn, in Cocoa screen coordinates (origin bottom left), for the cards and the chip to keep clear of.
    var statusScreenFrame: CGRect? { statusFrame?.offsetBy(dx: origin.x, dy: origin.y) }

    /// Where the one flame is (AppKit screen coordinates): the label hangs under it. Nil with no flame to hang from.
    private var flame: CGPoint?

    func setFlame(at point: CGPoint?) {
        flame = point
        updateStatus()
    }

    /// Window numbers of this overlay, for the capture filter.
    var windowNumber: Int? { panel.flatMap { $0.windowNumber > 0 ? $0.windowNumber : nil } }

    private func ensurePanel() -> NSPanel {
        let union = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        if let panel {
            if panel.frame != union { panel.setFrame(union, display: false) }
            origin = union.origin
            return panel
        }
        let panel = NSPanel(contentRect: union, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        OwnWindowRegistry.shared.register(panel, name: "flame overlay", role: .passThrough)
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        // An NSPanel hides when the app deactivates by default. The label and the flame stay up whichever app is in front.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        canvas.frame = CGRect(origin: .zero, size: union.size)
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        origin = union.origin
        self.panel = panel
        return panel
    }

    fileprivate func local(_ point: DesktopPoint) -> CGPoint {
        CGPoint(x: point.x - origin.x, y: mainHeight - point.y - origin.y)
    }

    fileprivate func local(_ rect: DesktopRect) -> CGRect {
        CGRect(x: rect.x - origin.x, y: mainHeight - rect.y - rect.height - origin.y, width: rect.width, height: rect.height)
    }

    /// Sets the words under the flame, or hides them. The label is the existing one in the overlay, so it never takes a click.
    func setStatus(_ text: String?) {
        statusText = text.flatMap { $0.isEmpty ? nil : $0 }
        updateStatus()
    }

    /// Places the label under the one flame wherever it is: at its rest by the pet, beside the pointer or where it stayed.
    private func updateStatus() {
        guard let text = statusText else {
            canvas.setStatus(nil, frame: nil)
            if statusFrame != nil {
                statusFrame = nil
                onStatusDrawn?(nil)
            }
            if !lanternShown { panel?.orderOut(nil) }
            return
        }
        let panel = ensurePanel()
        canvas.anchor = flame.map { CGPoint(x: $0.x - origin.x, y: $0.y - origin.y) }
        guard let anchor = canvas.statusAnchor else {
            canvas.setStatus(nil, frame: nil)
            return
        }
        // The flame in global top-left points, 24 x 28 around its anchor.
        let center = DesktopPoint(x: Double(anchor.x + origin.x), y: Double(mainHeight - anchor.y - origin.y))
        let flame = DesktopRect(x: center.x - 12, y: center.y - 14, width: 24, height: 28)
        let screens = NSScreen.screens.map { DesktopRect(x: $0.frame.minX, y: mainHeight - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        let display = screens.first { $0.contains(center) } ?? screens.first ?? DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let size = DesktopPoint(x: Double(DesktopOverlayCanvas.statusWidth(of: text)), y: Double(DesktopOverlayCanvas.statusHeight))
        let frame = DesktopStatusPlacement.frame(flame: flame, size: size, display: display)
        canvas.setStatus(text, frame: local(frame))
        statusFrame = local(frame)
        if !panel.isVisible { panel.orderFrontRegardless() }
        onStatusDrawn?(text)
    }

    /// Draws the outline, label and effect for the next action, or clears them.
    func show(_ highlight: DesktopHighlight?) {
        guard let highlight else { return clear() }
        let panel = ensurePanel()
        func shape(_ value: DesktopHighlight.Shape) -> DesktopOverlayCanvas.Shape {
            switch value {
            case .outline(let rect): return .outline(local(rect))
            case .ring(let point): return .ring(local(point))
            }
        }
        lanternShown = true
        canvas.show(shape(highlight.shape), drop: highlight.drop.map(shape), effect: highlight.effect, calm: reduceMotion)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func clear() { canvas.clearHighlight() }

    /// Takes the outline down and the overlay with it, unless the label still shows.
    func hide() {
        canvas.reset()
        lanternShown = false
        updateStatus()
        if statusText == nil { panel?.orderOut(nil) }
    }
}

/// Core Animation layers only: they animate when told to and cost nothing while still.
final class DesktopOverlayCanvas: NSView {
    /// Draws the ripple, sparks and ember trail as still shapes, for pictures made without a screen.
    var still = false

    enum Shape { case outline(CGRect), ring(CGPoint) }

    private let orange = NSColor(srgbRed: 1, green: 0.62, blue: 0.2, alpha: 1)
    private let outline = CAShapeLayer()
    private let dropOutline = CAShapeLayer()
    private let label = CATextLayer()
    private let labelBack = CALayer()
    /// A flame for pictures made without the avatar panel (previews and tests). The marker never shows it.
    private let flame = CALayer()
    /// Where the one flame is, in this canvas's coordinates. The label hangs under it.
    var anchor: CGPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        for item in [outline, dropOutline] {
            item.fillColor = orange.withAlphaComponent(0.10).cgColor
            item.strokeColor = orange.cgColor
            item.lineWidth = 2
            item.shadowColor = orange.cgColor
            item.shadowOpacity = 0.9
            item.shadowRadius = 8
            item.shadowOffset = .zero
            item.opacity = 0
            layer?.addSublayer(item)
        }
        dropOutline.lineDashPattern = [6, 4]
        dropOutline.fillColor = nil
        outline.lineDashPattern = nil
        // Black at 85 % with a 1 pt white border at 20 %, and 12 pt semibold white text.
        labelBack.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        labelBack.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        labelBack.borderWidth = 1
        labelBack.cornerRadius = 7
        labelBack.opacity = 0
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.fontSize = 12
        label.foregroundColor = NSColor.white.cgColor
        label.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        labelBack.addSublayer(label)
        layer?.addSublayer(labelBack)
        flame.contents = MainActor.assumeIsolated { NSImage.flame(size: CGSize(width: 24, height: 28)) } // the class is @MainActor, so init runs on main
        flame.bounds = CGRect(x: 0, y: 0, width: 24, height: 28)
        flame.shadowColor = orange.cgColor
        flame.shadowOpacity = 0.9
        flame.shadowRadius = 6
        flame.shadowOffset = .zero
        flame.opacity = 0
        layer?.addSublayer(flame)
    }

    required init?(coder: NSCoder) { nil }

    /// Text and images follow the screen's scale, now and after the window moves to another display or the resolution changes.
    private var screenScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func applyScale() {
        let scale = screenScale
        layer?.contentsScale = scale
        for item in [label, flame, outline, dropOutline] as [CALayer] { item.contentsScale = scale }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyScale()
    }

    private func path(for shape: Shape) -> (CGPath, CGRect) {
        switch shape {
        case .outline(let rect):
            let inset = rect.insetBy(dx: -3, dy: -3)
            return (CGPath(roundedRect: inset, cornerWidth: 7, cornerHeight: 7, transform: nil), inset)
        case .ring(let point):
            let rect = CGRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32)
            return (CGPath(ellipseIn: rect, transform: nil), rect)
        }
    }

    func show(_ shape: Shape, drop: Shape?, effect: DesktopHighlight.Effect, calm: Bool) {
        let (path, frame) = path(for: shape)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.path = path
        outline.opacity = 1
        if let drop {
            dropOutline.path = self.path(for: drop).0
            dropOutline.opacity = 1
        } else {
            dropOutline.opacity = 0
        }
        if effect == .drag { outline.lineDashPattern = [6, 4]; outline.fillColor = nil } else { outline.lineDashPattern = nil; outline.fillColor = orange.withAlphaComponent(0.10).cgColor }
        applyScale()
        CATransaction.commit()
        if effect == .click { ripple(at: CGPoint(x: frame.midX, y: frame.midY), calm: calm) }
    }

    static let statusHeight: CGFloat = 24

    /// The pill's width for a text: the measured width of the text and 9 pt of padding on each side.
    static func statusWidth(of text: String) -> CGFloat {
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width
        return ceil(width) + 18
    }

    /// Where the label hangs from: the flame's centre. Nil with no flame.
    var statusAnchor: CGPoint? { anchor }

    /// Draws the label in `frame` (canvas coordinates), or hides it. It is one static-text element for VoiceOver and never announces.
    func setStatus(_ text: String?, frame: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let text, let frame else {
            labelBack.opacity = 0
            labelElement = nil
            return
        }
        applyScale()
        label.string = text
        label.frame = CGRect(x: 9, y: 4, width: frame.width - 18, height: 16)
        labelBack.bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        labelBack.position = CGPoint(x: frame.midX, y: frame.midY)
        labelBack.opacity = 1
        // The canvas is as large as the display. If it were the element, the system's hit test would answer ironpet at every point of
        // the display while the label shows, and a click on another app would be refused as "in ironpet". The label is a child element
        // with its own frame, and the canvas is never an element.
        let element = NSAccessibilityElement()
        element.setAccessibilityRole(.staticText)
        element.setAccessibilityLabel("Desktop helper status")
        element.setAccessibilityValue(text)
        element.setAccessibilityParent(self)
        element.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: frame))
        labelElement = element
    }

    /// The label's own Accessibility element, or nil while no label shows.
    private(set) var labelElement: NSAccessibilityElement?

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { labelElement.map { [$0] } ?? [] }

    /// Only the label answers a hit test, so no other point of the display lands on the canvas.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let labelElement, labelElement.accessibilityFrame().contains(point) else { return nil }
        return labelElement
    }

    private func ripple(at point: CGPoint, calm: Bool) {
        if still {
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: CGRect(x: -18, y: -18, width: 36, height: 36), transform: nil)
            ring.position = point
            ring.fillColor = nil
            ring.strokeColor = orange.withAlphaComponent(0.7).cgColor
            ring.lineWidth = 2
            layer?.addSublayer(ring)
            for angle in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 3) {
                let spark = CALayer()
                spark.backgroundColor = orange.cgColor
                spark.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
                spark.cornerRadius = 2
                spark.position = CGPoint(x: point.x + 30 * cos(angle), y: point.y + 30 * sin(angle))
                layer?.addSublayer(spark)
            }
            return
        }
        if calm {
            let tighten = CABasicAnimation(keyPath: "lineWidth")
            tighten.fromValue = 4
            tighten.toValue = 2
            tighten.duration = 0.15
            outline.add(tighten, forKey: "tighten")
            return
        }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -6, y: -6, width: 12, height: 12), transform: nil)
        ring.position = point
        ring.fillColor = nil
        ring.strokeColor = orange.cgColor
        ring.lineWidth = 2
        layer?.addSublayer(ring)
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.5
        grow.toValue = 4
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.42
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
        for angle in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 3) {
            let spark = CALayer()
            spark.backgroundColor = orange.cgColor
            spark.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
            spark.cornerRadius = 2
            spark.position = point
            layer?.addSublayer(spark)
            CATransaction.begin()
            CATransaction.setCompletionBlock { spark.removeFromSuperlayer() }
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = point
            move.toValue = CGPoint(x: point.x + 26 * cos(angle), y: point.y + 26 * sin(angle))
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = 1
            out.toValue = 0
            let sparkGroup = CAAnimationGroup()
            sparkGroup.animations = [move, out]
            sparkGroup.duration = 0.42
            spark.add(sparkGroup, forKey: "spark")
            CATransaction.commit()
        }
    }

    /// Draws a flame at `center` for a picture, and hangs the label from it. The helper's own flame is the avatar panel.
    func drawStillFlame(at center: CGPoint) {
        anchor = center
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flame.position = center
        flame.opacity = 1
        CATransaction.commit()
    }

    func clearHighlight() {
        CATransaction.begin()
        let out = CABasicAnimation(keyPath: "opacity")
        out.fromValue = 1
        out.toValue = 0
        out.duration = 0.15
        for item in [outline, dropOutline] { item.opacity = 0; item.add(out, forKey: "out") }
        CATransaction.commit()
    }

    func reset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [outline, dropOutline, flame] { item.opacity = 0; item.removeAllAnimations() }
        CATransaction.commit()
    }
}
