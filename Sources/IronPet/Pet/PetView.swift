import AppKit
import IronPetCore

final class PetView: NSView {
    var onClick: (() -> Void)?
    /// A click on the number badge, which opens what the number counts.
    var onBadgeClick: (() -> Void)?
    var onDragEnded: (() -> Void)?
    var contextMenu: (() -> NSMenu)?
    var onRecordingClick: (() -> Void)?
    /// A click on the update badge, which installs a downloaded update and restarts the app.
    var onUpdateClick: (() -> Void)?

    /// Set while a downloaded update waits for a quiet moment. Drawn in the top left corner, away from the number badge.
    var updateReady = false {
        didSet { if updateReady != oldValue { needsDisplay = true } }
    }
    static let updateBadgeDiameter: CGFloat = 20

    /// What the badges, the highlight and the Recording button are multiplied by: 1 at Medium, the size the points below are drawn for.
    static func sizeFactor(in bounds: CGRect) -> CGFloat {
        bounds.width > 0 ? bounds.width / (Atlas.cell.width * 0.6) : 1
    }

    static func updateBadgeRect(in bounds: CGRect) -> CGRect {
        let k = sizeFactor(in: bounds), diameter = updateBadgeDiameter * k
        return CGRect(x: bounds.minX + 2 * k, y: bounds.maxY - diameter - 2 * k, width: diameter, height: diameter)
    }

    /// Whether `point` hits the update badge, with the same slop as the number badge. False while no update is waiting.
    static func updateBadgeHit(_ point: CGPoint, in bounds: CGRect, shown: Bool) -> Bool {
        guard shown else { return false }
        let rect = updateBadgeRect(in: bounds)
        return hypot(point.x - rect.midX, point.y - rect.midY) <= rect.width / 2 + badgeSlop
    }

    /// Set on the pet of the active agent while more than one pet is on screen: an accent ellipse under its feet.
    var isHighlighted = false {
        didSet { if isHighlighted != oldValue { needsDisplay = true } }
    }

    /// The highlight ellipse, centred under the pet in a view with these bounds.
    static func highlightRect(in bounds: CGRect) -> CGRect {
        let k = sizeFactor(in: bounds)
        return CGRect(x: bounds.midX - bounds.width * 0.3, y: k, width: bounds.width * 0.6, height: 9 * k)
    }

    enum Recording { case none, shown, hidden }
    /// `.hidden` means a meeting is recording and its bubble is closed, so the pet shows a Recording button.
    var recording: Recording = .none {
        didSet { if recording != oldValue { needsDisplay = true } }
    }
    private var recordingRect: CGRect {
        let k = Self.sizeFactor(in: bounds)
        return CGRect(x: bounds.midX - 38 * k, y: 4 * k, width: 76 * k, height: 20 * k)
    }

    private var atlas: Atlas?
    private(set) var mood: PetMood = .idle
    private var badge = 0
    static let badgeDiameter: CGFloat = 22
    /// Extra points around the drawn badge circle that still count as a click on it.
    static let badgeSlop: CGFloat = 4

    /// The drawn badge circle, in the top right corner of a view with these bounds.
    static func badgeRect(in bounds: CGRect) -> CGRect {
        let k = sizeFactor(in: bounds), diameter = badgeDiameter * k
        return CGRect(x: bounds.maxX - diameter - 2 * k, y: bounds.maxY - diameter - 2 * k, width: diameter, height: diameter)
    }

    /// Whether `point` hits the badge: its circle plus `badgeSlop`. False while no badge is drawn.
    static func badgeHit(_ point: CGPoint, in bounds: CGRect, badgeShown: Bool) -> Bool {
        guard badgeShown else { return false }
        let rect = badgeRect(in: bounds)
        let radius = rect.width / 2 + badgeSlop
        return hypot(point.x - rect.midX, point.y - rect.midY) <= radius
    }

    private var badgeShown: Bool { badge > 0 && [.needsInput, .failed, .done].contains(mood) }
    private var row: AtlasRow = .idle
    private var frameIndex = 0
    private var frameElapsed: Double = 0
    private var lookIndex: Int?

    private var dragDirection: Int?
    private var dragStart: NSPoint?
    private var windowStart: NSPoint?
    private var didDrag = false
    private var lastDragTime = Date.distantPast

    init(atlas: Atlas?, size: CGSize) {
        self.atlas = atlas
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A short squash for desktop mode turning on or off. Only the view's layer animates, so the window never moves or resizes.
    func squash(duration: TimeInterval = 0.3) {
        wantsLayer = true
        guard let layer else { return }
        let half = bounds.height / 2
        // Scales about the bottom center, so the pet stays on its feet.
        func about(_ x: CGFloat, _ y: CGFloat) -> NSValue {
            var transform = CATransform3DMakeTranslation(0, half, 0)
            transform = CATransform3DConcat(transform, CATransform3DMakeScale(x, y, 1))
            transform = CATransform3DConcat(transform, CATransform3DMakeTranslation(0, -half, 0))
            return NSValue(caTransform3D: transform)
        }
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = [about(1, 1), about(1.12, 0.84), about(0.96, 1.06), about(1, 1)]
        animation.keyTimes = [0, 0.35, 0.7, 1]
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "squash")
    }

    func setAtlas(_ newAtlas: Atlas?) {
        atlas = newAtlas
        play(atlas?.has(mood.row) == false ? mood.fallbackRow : mood.row)
        needsDisplay = true
        onNeedsTick?()
    }

    func show(_ newMood: PetMood, badge newBadge: Int) {
        badge = newBadge
        if newMood != mood {
            mood = newMood
            play(atlas?.has(newMood.row) == false ? newMood.fallbackRow : newMood.row)
            onNeedsTick?()
        }
        needsDisplay = true
    }

    /// Plays the run row for a moment, as if dragged; call every frame to keep running.
    func run(direction: Int) {
        let starting = dragDirection == nil
        dragDirection = direction
        lastDragTime = Date()
        if starting { onNeedsTick?() }
    }

    private func play(_ r: AtlasRow) {
        row = r
        frameIndex = 0
        frameElapsed = 0
    }

    private var activeRow: AtlasRow {
        if let d = dragDirection { return d > 0 ? .runRight : .runLeft }
        return row
    }

    /// What the last tick drew. `tick` marks the view for display only when this changes.
    private struct Drawn: Equatable {
        var row: AtlasRow
        var frameIndex: Int
        var lookIndex: Int?
    }
    private var lastDrawn: Drawn?
    /// How many times the view was marked for display. Tests read it, because AppKit clears `needsDisplay` on its own.
    private(set) var displayRequests = 0
    override var needsDisplay: Bool {
        didSet { if needsDisplay { displayRequests += 1 } }
    }
    /// Whether the pointer was inside the eye-follow range at the last look. Nil while the pet cannot follow it.
    private var pointerInRange: Bool?
    /// Called when the pet needs a tick sooner than the timer planned: a new mood or atlas, or a drag.
    var onNeedsTick: (() -> Void)?

    /// Advances the animation by `dt`, redraws only when what the pet shows changed, and returns what the clock needs to pick the next tick.
    @discardableResult
    func tick(_ dt: Double) -> PetFrameClock.State {
        if dragDirection != nil, Date().timeIntervalSince(lastDragTime) > 0.15 { dragDirection = nil }
        updateLook()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let sleeping = mood == .sleeping
        if sleeping || reduceMotion {
            frameIndex = 0
        } else {
            advance(dt)
        }
        let drawn = Drawn(row: activeRow, frameIndex: frameIndex, lookIndex: lookIndex)
        if drawn != lastDrawn {
            lastDrawn = drawn
            needsDisplay = true
        }
        let r = activeRow
        let last = r.durations.count - 1
        // A row that does not loop and has no follow-up holds its last frame for good.
        let settled = !r.loops && dragDirection == nil && frameIndex >= last && mood.followUp == nil
        let remaining = settled ? nil : max(0, r.durations[min(frameIndex, last)] - frameElapsed)
        let pointer: PetFrameClock.Pointer = switch pointerInRange {
        case nil: .notFollowing
        case true?: .near
        case false?: .far
        }
        return PetFrameClock.State(sleeping: sleeping, reduceMotion: reduceMotion, dragging: dragDirection != nil,
                                   playingOnce: !r.loops && !settled && dragDirection == nil,
                                   untilNextFrame: remaining, pointer: pointer)
    }

    private func advance(_ dt: Double) {
        let r = activeRow
        frameElapsed += dt
        while frameElapsed >= r.durations[min(frameIndex, r.durations.count - 1)] {
            frameElapsed -= r.durations[min(frameIndex, r.durations.count - 1)]
            frameIndex += 1
            guard frameIndex >= r.durations.count else { continue }
            if r.loops || dragDirection != nil {
                frameIndex = 0
            } else if let next = mood.followUp {
                play(next)
                return
            } else {
                frameIndex = r.durations.count - 1
                frameElapsed = 0
                return
            }
        }
    }

    /// While idle the eyes follow the cursor; inside the deadzone or far away, fall back to idle.
    private func updateLook() {
        lookIndex = nil
        pointerInRange = nil
        guard mood == .idle, row == .idle, dragDirection == nil, let window, atlas?.look.count == 16 else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - window.frame.midX, dy = mouse.y - window.frame.midY
        let distance = hypot(dx, dy)
        pointerInRange = distance < 500
        guard distance > 70, distance < 500 else { return }
        var degrees = atan2(dx, dy) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        lookIndex = Int((degrees / 22.5).rounded()) % 16
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        if isHighlighted { drawHighlight() }
        ctx.saveGState()
        ctx.setAlpha(mood == .sleeping ? 0.55 : 1)
        if let atlas {
            let image = lookIndex.map { atlas.look[$0] } ?? atlas.frame(activeRow, frameIndex)
            if let image { ctx.draw(image, in: bounds) }
        } else {
            drawPlaceholder(ctx)
        }
        ctx.restoreGState()
        if badgeShown { drawBadge() }
        if updateReady { drawUpdateBadge() }
        if recording == .hidden { drawRecordingButton() }
    }

    private func drawHighlight() {
        let rect = Self.highlightRect(in: bounds)
        NSColor.controlAccentColor.withAlphaComponent(0.35).setFill()
        NSBezierPath(ovalIn: rect).fill()
        NSColor.controlAccentColor.setStroke()
        let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        ring.stroke()
    }

    private func drawRecordingButton() {
        let rect = recordingRect, k = Self.sizeFactor(in: bounds)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: rect.minX + 8 * k, y: rect.midY - 3.5 * k, width: 7 * k, height: 7 * k)).fill()
        let text = NSAttributedString(string: "Recording", attributes: [
            .font: NSFont.boldSystemFont(ofSize: 10 * k), .foregroundColor: NSColor.white,
        ])
        let s = text.size()
        text.draw(at: NSPoint(x: rect.minX + 19 * k, y: rect.midY - s.height / 2))
    }

    private func drawPlaceholder(_ ctx: CGContext) {
        let body = bounds.insetBy(dx: bounds.width * 0.15, dy: bounds.height * 0.18)
        let color: NSColor = switch mood {
        case .needsInput: .systemOrange
        case .failed: .systemRed
        case .done: .systemGreen
        case .working: .systemBlue
        default: .systemIndigo
        }
        color.setFill()
        NSBezierPath(roundedRect: body, xRadius: body.width * 0.3, yRadius: body.width * 0.3).fill()
        NSColor.white.setFill()
        let eye = body.width * 0.12
        for x in [body.midX - body.width * 0.18, body.midX + body.width * 0.18] {
            NSBezierPath(ovalIn: CGRect(x: x - eye / 2, y: body.midY, width: eye, height: eye * 1.3)).fill()
        }
    }

    private func drawBadge() {
        let color: NSColor = switch mood {
        case .needsInput: .systemOrange
        case .failed: .systemRed
        default: .systemGreen
        }
        let rect = Self.badgeRect(in: bounds)
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
        let text = NSAttributedString(string: "\(badge)", attributes: [
            .font: NSFont.boldSystemFont(ofSize: 12 * Self.sizeFactor(in: bounds)), .foregroundColor: NSColor.white,
        ])
        let s = text.size()
        text.draw(at: NSPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
    }

    private func drawUpdateBadge() {
        let rect = Self.updateBadgeRect(in: bounds)
        NSColor.systemBlue.setFill()
        NSBezierPath(ovalIn: rect).fill()
        guard let arrow = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: "Update ready")?
            .withSymbolConfiguration(.init(pointSize: 11 * Self.sizeFactor(in: bounds), weight: .bold)) else { return }
        let tinted = arrow.copy() as! NSImage
        tinted.lockFocus()
        NSColor.white.set()
        NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.draw(in: NSRect(x: rect.midX - tinted.size.width / 2, y: rect.midY - tinted.size.height / 2,
                               width: tinted.size.width, height: tinted.size.height))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        windowStart = window?.frame.origin
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let origin = windowStart, let window else { return }
        let now = NSEvent.mouseLocation
        if hypot(now.x - start.x, now.y - start.y) > 3 { didDrag = true }
        window.setFrameOrigin(NSPoint(x: origin.x + now.x - start.x, y: origin.y + now.y - start.y))
        if abs(event.deltaX) > 0.5 {
            let starting = dragDirection == nil
            dragDirection = event.deltaX > 0 ? 1 : -1
            if starting { onNeedsTick?() }
        }
        lastDragTime = Date()
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        if dragDirection != nil {
            dragDirection = nil
            onNeedsTick?()
        }
        if didDrag {
            onDragEnded?()
        } else if recording == .hidden, recordingRect.contains(convert(event.locationInWindow, from: nil)) {
            onRecordingClick?()
        } else if Self.updateBadgeHit(convert(event.locationInWindow, from: nil), in: bounds, shown: updateReady) {
            onUpdateClick?()
        } else if Self.badgeHit(convert(event.locationInWindow, from: nil), in: bounds, badgeShown: badgeShown) {
            onBadgeClick?()
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = contextMenu?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}
