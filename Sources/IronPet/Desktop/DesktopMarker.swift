import AppKit
import IronPetCore

/// The second flame and the outline of the "Lantern" look. One borderless panel over all displays draws them: it ignores the mouse, never
/// takes focus, is left out of screenshots and capture, and is hidden (no timers, no display link) whenever nothing is shown.
@MainActor
final class DesktopMarker {
    private(set) var panel: NSPanel?
    let canvas = DesktopOverlayCanvas()
    private var origin = CGPoint.zero
    private var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// True while the flame or an outline is showing.
    private(set) var lanternShown = false
    /// The one label under the flame (`DesktopStatusLabel`). Nil hides it.
    private var statusText: String?
    /// Told with the text each time the label is drawn, and with nil when it is taken down. A label that cannot be drawn yet says nothing.
    var onStatusDrawn: ((String?) -> Void)?
    /// Where the label was last drawn, in the canvas's coordinates.
    private(set) var statusFrame: CGRect?
    /// Areas the label keeps out of: the cards and the task chip, in global top-left points.
    private var statusAvoid: [DesktopRect] = []
    /// Where the flame last went for a pointer action, so the label never covers it.
    private var targetPoint: DesktopPoint?

    /// The shape of the flying companion and where it rests beside the pet (AppKit screen coordinates). It starts there and flies back.
    private var companion = Config.DesktopCompanion.flame
    private var home: CGPoint?

    func setCompanion(_ shape: Config.DesktopCompanion, home point: CGPoint?) {
        home = point
        defer { updateStatus() }
        if shape != companion {
            companion = shape
            canvas.setCompanion(shape)
        }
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

    /// Flies the flame to a point (accessibility coordinates). Nothing waits for it.
    func move(to point: DesktopPoint?) {
        guard let point else { return }
        let panel = ensurePanel()
        lanternShown = true
        canvas.home = home.map { CGPoint(x: $0.x - origin.x, y: $0.y - origin.y) }
        canvas.flyFlame(to: local(point), duration: reduceMotion ? 0 : 0.2, fade: reduceMotion)
        targetPoint = point
        if !panel.isVisible { panel.orderFrontRegardless() }
        updateStatus()
    }

    /// Sets the words under the flame, or hides them. The label is the existing one in the overlay, so it never takes a click.
    func setStatus(_ text: String?, avoid: [DesktopRect]) {
        statusText = text.flatMap { $0.isEmpty ? nil : $0 }
        statusAvoid = avoid
        updateStatus()
    }

    /// Places the label under the flame wherever it is: at its rest by the pet, beside the pointer or flying between them.
    private func updateStatus() {
        guard let text = statusText else {
            canvas.setStatus(nil, frame: nil)
            if statusFrame != nil {
                statusFrame = nil
                onStatusDrawn?(nil)
            }
            if !lanternShown, !canvas.isFlyingHome { panel?.orderOut(nil) }
            return
        }
        let panel = ensurePanel()
        canvas.home = home.map { CGPoint(x: $0.x - origin.x, y: $0.y - origin.y) }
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
        let target = lanternShown && !canvas.isFlyingHome ? targetPoint : nil
        let frame = DesktopStatusPlacement.frame(flame: flame, size: size, target: target, display: display, avoid: statusAvoid)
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

    func hide() {
        // The companion flies back to the pet; with Reduce Motion it fades where it is.
        if reduceMotion { canvas.reset() } else { canvas.flyHome(duration: 0.25) }
        lanternShown = false
        targetPoint = nil
        updateStatus()
        guard canvas.isFlyingHome else {
            if statusText == nil { panel?.orderOut(nil) }
            return
        }
        // The panel stays up until the flight home ends.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.lanternShown, self.statusText == nil else { return }
            self.panel?.orderOut(nil)
        }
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
    private let flame = CALayer()
    private var trail: [CALayer] = []
    private var flamePoint: CGPoint?
    /// Where the companion rests beside the pet, in this canvas's coordinates. It flies from here to the first target and back.
    var home: CGPoint?
    private(set) var isFlyingHome = false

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

    /// Where the label hangs from: the flame's rest, or the pet's resting spot while the flame is home. Nil with neither.
    var statusAnchor: CGPoint? { flamePoint ?? home }

    /// Draws the label in `frame` (canvas coordinates), or hides it. It is one static-text element for VoiceOver and never announces.
    func setStatus(_ text: String?, frame: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let text, let frame else {
            labelBack.opacity = 0
            setAccessibilityElement(false)
            return
        }
        applyScale()
        label.string = text
        label.frame = CGRect(x: 9, y: 4, width: frame.width - 18, height: 16)
        labelBack.bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        labelBack.position = CGPoint(x: frame.midX, y: frame.midY)
        labelBack.opacity = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Desktop helper status")
        setAccessibilityValue(text)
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

    /// Flies the flame, leaving a short ember trail. With Reduce Motion it fades in at the new place.
    func flyFlame(to point: CGPoint, duration: Double, fade: Bool) {
        // The flame rests on the corner of the target, not on top of it.
        let rest = CGPoint(x: point.x + 14, y: point.y + 14)
        let start = flamePoint ?? home ?? rest
        flamePoint = rest
        isFlyingHome = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flame.position = rest
        flame.opacity = 1
        CATransaction.commit()
        if fade {
            let appear = CABasicAnimation(keyPath: "opacity")
            appear.fromValue = 0
            appear.toValue = 1
            appear.duration = 0.15
            flame.add(appear, forKey: "appear")
            return
        }
        let fly = CABasicAnimation(keyPath: "position")
        fly.fromValue = start
        fly.toValue = rest
        fly.duration = duration
        fly.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flame.add(fly, forKey: "fly")
        guard start != rest else { return }
        if still {
            for index in 1...4 {
                let ember = CALayer()
                ember.backgroundColor = orange.withAlphaComponent(0.85 - 0.15 * CGFloat(index)).cgColor
                ember.bounds = CGRect(x: 0, y: 0, width: 6 - CGFloat(index) * 0.8, height: 6 - CGFloat(index) * 0.8)
                ember.cornerRadius = 3
                ember.position = CGPoint(x: rest.x + (start.x - rest.x) * CGFloat(index) / 5, y: rest.y + (start.y - rest.y) * CGFloat(index) / 5)
                layer?.addSublayer(ember)
            }
            return
        }
        for index in 1...3 {
            let ember = CALayer()
            ember.backgroundColor = orange.cgColor
            ember.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
            ember.cornerRadius = 2.5
            let at = CGPoint(x: start.x + (rest.x - start.x) * CGFloat(index) / 4, y: start.y + (rest.y - start.y) * CGFloat(index) / 4)
            ember.position = at
            layer?.addSublayer(ember)
            CATransaction.begin()
            CATransaction.setCompletionBlock { ember.removeFromSuperlayer() }
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = 0.8
            out.toValue = 0
            out.duration = 0.4
            out.beginTime = CACurrentMediaTime() + duration * Double(index) / 4
            out.fillMode = .backwards
            ember.opacity = 0
            ember.add(out, forKey: "ember")
            CATransaction.commit()
        }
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

    /// Re-draws the flying companion in another shape.
    func setCompanion(_ shape: Config.DesktopCompanion) {
        // The star and heart are square, so they get a square layer instead of the flame's tall one.
        let size = shape == .flame ? CGSize(width: 24, height: 28) : CGSize(width: 24, height: 24)
        flame.bounds = CGRect(origin: .zero, size: size)
        flame.contents = MainActor.assumeIsolated { NSImage.flame(size: size, companion: shape) }
    }

    /// Flies the companion back to where it rests, then hides it.
    func flyHome(duration: Double) {
        guard let home, let from = flamePoint, flame.opacity > 0 else { return reset() }
        isFlyingHome = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in if self?.isFlyingHome == true { self?.reset() } }
        flame.removeAllAnimations()
        CATransaction.setDisableActions(true)
        flame.position = home
        flamePoint = nil
        let back = CABasicAnimation(keyPath: "position")
        back.fromValue = from
        back.toValue = home
        back.duration = duration
        back.timingFunction = CAMediaTimingFunction(name: .easeIn)
        flame.add(back, forKey: "home")
        CATransaction.commit()
    }

    func reset() {
        isFlyingHome = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [outline, dropOutline, flame] { item.opacity = 0; item.removeAllAnimations() }
        flamePoint = nil
        CATransaction.commit()
    }
}
