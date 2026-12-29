import AppKit
import IronPetCore
import IronPetMacServer
import SwiftUI

/// Where the avatar sits in its window and how it moves in each look. Pure functions of the look and the time, so the view only draws.
enum DesktopAvatarPose {
    /// The window is square and the avatar rests at its center.
    static let windowSize = CGSize(width: 200, height: 200)
    static let rest = CGPoint(x: 100, y: 100)

    struct Pose: Equatable {
        var offset = CGSize.zero
        var rotation = 0.0
        var glow = 5.0
        /// The sprite's opacity. Only the thinking look changes it.
        var opacity = 1.0
    }

    /// `t` is the seconds since the look began. `head` is the offset from the resting spot to the point above the pet's head. While the
    /// pointer rests on the avatar (`hovered`) it holds its resting pose, so the x and the avatar line up in every look.
    static func pose(_ look: DesktopAvatarLook, t: Double, head: CGSize, reduceMotion: Bool, hovered: Bool = false) -> Pose {
        // An opacity change is not motion, so the thinking pulse also runs with Reduce Motion on. The pointer on the avatar holds it still.
        if look == .thinking, !hovered { return Pose(opacity: DesktopThinkingMotion.pulseOpacity(t: t)) }
        guard !reduceMotion, !hovered else { return Pose() }
        switch look {
        case .off, .stopped: return Pose()
        case .listening, .hearing: return Pose(glow: 5 + 2 * sin(t * 1.6))
        case .gotIt:
            let p = min(1, t / 0.5)
            return Pose(offset: CGSize(width: 0, height: -7 * sin(p * .pi)))
        case .thinking: return Pose()
        case .actingClick: return Pose(offset: CGSize(width: 0, height: -2 * sin(t * 5)))
        case .actingTyping: return Pose(offset: CGSize(width: 4 * sin(t * 3), height: -5 * abs(sin(t * 6))))
        case .asking: return Pose(offset: CGSize(width: 0, height: -6 * abs(sin(t * 4))), rotation: 0.22 * sin(t * 4), glow: 8)
        case .done:
            let p = min(1, t / 0.6)
            return Pose(offset: CGSize(width: 0, height: -18 * sin(p * .pi)), rotation: 2 * .pi * p)
        case .failed:
            let p = min(1, t / 0.5)
            return Pose(offset: CGSize(width: 0, height: 4 * p), rotation: 0.35 * p, glow: 0)
        }
    }
}

/// Moves the avatar between the pet and its resting spot. At progress 0 it is inside the pet, small and turned; at 1 it rests. The arc
/// makes it hop on the way out and on the way back.
struct DesktopAvatarPop: GeometryEffect {
    var progress: Double
    /// The pet's center relative to the resting spot.
    var from: CGSize

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let p = max(0, min(1, progress))
        let scale = 0.25 + 0.75 * p
        let dx = from.width * (1 - p), dy = from.height * (1 - p) - 34 * sin(p * .pi)
        let angle = -4 * .pi * (1 - p)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var transform = CGAffineTransform(translationX: center.x + dx, y: center.y + dy)
        transform = transform.rotated(by: angle).scaledBy(x: scale, y: scale).translatedBy(x: -center.x, y: -center.y)
        return ProjectionTransform(transform)
    }
}

/// The helper's avatar in its window: the companion in the chosen shape, the sound ring around it, and the motion of the current look.
/// With `time` set it draws one still frame, for previews. The window is click-through, except for the x while the pointer rests on the avatar.
struct DesktopAvatarView: View {
    @ObservedObject var model: DesktopAvatarModel
    var reduceMotion = false
    var time: Double?
    @State private var appear: Double
    @State private var since = Date()
    @State private var puff = false
    @State private var puffArmed = false

    init(model: DesktopAvatarModel, reduceMotion: Bool = false, time: Double? = nil) {
        self.model = model
        self.reduceMotion = reduceMotion
        self.time = time
        _appear = State(initialValue: time == nil ? 0 : 1)
    }

    private var plan: DesktopMotionPlan { DesktopMotionPlan.make(reduceMotion: reduceMotion) }

    var body: some View {
        Group {
            if let time { scene(model.look, t: time, date: Date()) } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: model.presentation == .hidden && appear == 0)) { timeline in
                    scene(model.look, t: timeline.date.timeIntervalSince(since), date: timeline.date)
                }
            }
        }
        .frame(width: DesktopAvatarPose.windowSize.width, height: DesktopAvatarPose.windowSize.height)
        .onChange(of: model.presentation) { _, presentation in present(presentation) }
        .onChange(of: model.look) { _, _ in since = Date() }
        .onAppear { if time == nil { present(model.presentation) } }
    }

    private func present(_ presentation: DesktopAvatarModel.Presentation) {
        switch presentation {
        case .hidden:
            withAnimation(.easeIn(duration: plan.disappearSeconds)) { appear = 0 }
            puffArmed = false
        case .popped:
            appear = 0
            puff = false
            puffArmed = plan.flies
            if plan.flies {
                // The pet squashes first, then the puff, then the avatar pops out.
                withAnimation(.timingCurve(0.2, 0.8, 0.3, 1, duration: plan.appearSeconds - 0.2).delay(0.2)) { appear = 1 }
                withAnimation(.easeOut(duration: 0.5).delay(0.15)) { puff = true }
            } else {
                withAnimation(.easeOut(duration: plan.appearSeconds)) { appear = 1 }
            }
        case .faded:
            puffArmed = false
            appear = 0
            withAnimation(.easeOut(duration: 0.15)) { appear = 1 }
        }
    }

    private func scene(_ look: DesktopAvatarLook, t: Double, date: Date) -> some View {
        let micOpen = model.micOpen || model.micLive
        let head = CGSize(width: model.petHead.x - DesktopAvatarPose.rest.x, height: model.petHead.y - DesktopAvatarPose.rest.y)
        let pose = DesktopAvatarPose.pose(look, t: t, head: head, reduceMotion: reduceMotion, hovered: model.closeHovered)
        let ring = DesktopAvatarRing.make(level: model.level, reduceMotion: reduceMotion)
        let popped = plan.flies && model.presentation != .faded
        let from = CGSize(width: model.petCenter.x - DesktopAvatarPose.rest.x, height: model.petCenter.y - DesktopAvatarPose.rest.y)
        let avatar = ZStack {
            puffView(from: from)
            ZStack {
                if look.showsRing(micOpen: micOpen, modeOn: model.modeOn) { ringView(ring, look: look, date: date) }
                AvatarBody(companion: model.companion, look: look)
                    .shadow(color: Color.orange.opacity(look == .failed ? 0 : 0.5), radius: pose.glow)
                    .rotationEffect(.radians(pose.rotation))
                    .offset(pose.offset)
                    .opacity(pose.opacity)
                if look == .done { sparks(t: t) }
                if look == .failed { smoke(t: t) }
            }
            .modifier(DesktopAvatarPop(progress: popped ? appear : 1, from: from))
            .opacity(popped ? min(1, appear * 6) : appear)
        }
        .accessibilityHidden(true)
        return ZStack {
            avatar
            if model.closeHovered, model.presentation != .hidden { closeButton }
        }
    }

    /// The x at the avatar's top right. It is the only control on the helper.
    private var closeButton: some View {
        Button { model.onClose() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: Self.closeDiameter, height: Self.closeDiameter)
                .background(Circle().fill(Color.black.opacity(0.6)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop and hide the helper")
        .position(x: DesktopAvatarPose.rest.x + Self.closeOffset(for: model.side).width, y: DesktopAvatarPose.rest.y + Self.closeOffset(for: model.side).height)
    }

    static let closeDiameter: CGFloat = 16
    /// The x's center relative to the avatar's resting spot: on the outer top corner, so it never lies over the pet.
    static func closeOffset(for side: DesktopHelperSide) -> CGSize {
        CGSize(width: side == .right ? 14 : -14, height: -14)
    }

    /// The ring around the avatar. Its size, brightness and pulse rate follow the smoothed level. The avatar inside keeps its size.
    private func ringView(_ ring: DesktopAvatarRing, look: DesktopAvatarLook, date: Date) -> some View {
        let base = AvatarBody.size(model.companion)
        let diameter = max(base.width, base.height) * 1.4
        let pulse = ring.pulsePeriod > 0 ? 0.5 + 0.5 * sin(date.timeIntervalSinceReferenceDate * 2 * .pi / ring.pulsePeriod) : 0.5
        let color = look == .asking ? Color.yellow : Color(red: 1, green: 0.62, blue: 0.2)
        return Circle()
            .strokeBorder(color.opacity(ring.opacity * (look == .asking ? 1 : 0.5 + 0.5 * pulse)), lineWidth: 2)
            .frame(width: diameter, height: diameter)
            .scaleEffect(ring.scale * (1 + (look == .asking ? 0.12 * pulse : 0.06 * pulse)))
    }

    /// The warm puff where the avatar leaves the pet.
    private func puffView(from: CGSize) -> some View {
        Circle()
            .fill(RadialGradient(colors: [Color(red: 1, green: 0.8, blue: 0.5).opacity(0.8), Color(red: 1, green: 0.6, blue: 0.3).opacity(0)],
                                 center: .center, startRadius: 0, endRadius: 26))
            .frame(width: 52, height: 52)
            .scaleEffect(puff ? 1.7 : 0.3)
            .opacity(puffArmed && !puff ? 0.9 : 0)
            .offset(CGSize(width: from.width * 0.85, height: from.height * 0.85))
    }

    private func sparks(t: Double) -> some View {
        let p = min(1, max(0, (t - 0.2) / 0.8))
        return ZStack {
            ForEach(0..<6, id: \.self) { index in
                let angle = Double(index) * .pi / 3
                Circle().fill(Color.yellow).frame(width: 3, height: 3)
                    .offset(x: cos(angle) * 22 * p, y: sin(angle) * 22 * p - 4)
                    .opacity(p > 0 && p < 1 ? 1 - p : 0)
            }
        }
    }

    private func smoke(t: Double) -> some View {
        let p: CGFloat = CGFloat(min(1, max(0, t / 1.2)))
        return ZStack {
            ForEach(0..<3, id: \.self) { index in
                smokePuff(index: index, progress: p)
            }
        }
    }

    private func smokePuff(index: Int, progress p: CGFloat) -> some View {
        let i = CGFloat(index)
        let size: CGFloat = 6 + i * 2
        let dx: CGFloat = (i - 1) * 5
        let dy: CGFloat = -14 - 16 * p - i * 3
        let alpha: Double = p < 1 ? Double(1 - p) : 0
        return Circle().fill(Color.gray.opacity(0.5)).frame(width: size, height: size)
            .offset(x: dx, y: dy)
            .opacity(alpha)
    }
}

/// The panel is a borderless `.nonactivatingPanel`: the first click on the x must act at once, without activating ironpet.
private final class DesktopAvatarHostingView: NSHostingView<DesktopAvatarView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The panel's drag handling (part AR). A mouse-down it takes belongs to it for the whole gesture, so the window below gets nothing.
    var onMouseDown: (() -> Bool)?
    var onMouseDragged: (() -> Void)?
    var onMouseUp: (() -> Void)?
    private var tracking = false

    override func mouseDown(with event: NSEvent) {
        if onMouseDown?() == true { tracking = true; return }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if tracking { onMouseDragged?(); return }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if tracking { tracking = false; onMouseUp?(); return }
        super.mouseUp(with: event)
    }
}

/// The window is larger than the flame and transparent. AppKit would push it below the menu bar, away from where the label and the hover area expect the flame.
private final class DesktopAvatarWindow: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The avatar's window: a click-through panel around the pet's side, left out of screenshots, hidden while the avatar is inside the pet.
/// It takes the pointer only while the pointer rests inside `closeArea(of:)`, so the x on the avatar can be clicked.
@MainActor
final class DesktopAvatarPanel {
    private let panel: NSPanel
    private let model: DesktopAvatarModel
    private let host: DesktopAvatarHostingView
    /// Whether the flame may be dragged now (part AR, S428): it rests or stayed after a task, and no task runs.
    var dragAllowed: () -> Bool = { false }
    /// The flame was dropped at this centre after a drag (AppKit screen coordinates, already inside its display).
    var onDrop: (CGPoint) -> Void = { _ in }
    private var drag: DesktopFlameDrag?
    private var hideTask: Task<Void, Never>?
    /// Where the helper rests after the last `place`, for the hover test.
    private(set) var spot: DesktopHelperSpot?
    /// Takes the pointer and shows the x while the pointer is inside the close area.
    private lazy var pointer = DesktopPointerArea(
        area: { [weak self] in
            guard let self, self.panel.isVisible, self.model.presentation != .hidden else { return nil }
            return self.spot.map { Self.closeArea(of: Self.rect($0.frame)) }
        },
        onChange: { [weak self] inside in self?.setHovered(inside) })

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// How long the flame takes to fly to an action.
    static let flyDuration = 0.2

    init(model: DesktopAvatarModel) {
        self.model = model
        panel = DesktopAvatarWindow(contentRect: NSRect(origin: .zero, size: DesktopAvatarPose.windowSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.ignoresMouseEvents = true
        OwnWindowRegistry.shared.register(panel, name: "avatar", role: .passThrough)
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.acceptsMouseMovedEvents = true
        host = DesktopAvatarHostingView(rootView: DesktopAvatarView(model: model, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
        panel.contentView = host
        host.onMouseDown = { [weak self] in self?.dragBegan() ?? false }
        host.onMouseDragged = { [weak self] in self?.dragMoved() }
        host.onMouseUp = { [weak self] in self?.dragEnded() }
    }

    /// His own resting spot for the flame (part AR), resolved against the displays. Nil rests beside the pet.
    var homeCenter: CGPoint?

    private static func point(_ p: CGPoint) -> DesktopPoint { DesktopPoint(x: p.x, y: p.y) }

    /// The x's rect in screen coordinates, with a little room: a mouse-down there is the x's, never a drag.
    private func closeButtonRect() -> CGRect? {
        guard let spot else { return nil }
        let offset = DesktopAvatarView.closeOffset(for: spot.side)
        let d = DesktopAvatarView.closeDiameter + 6
        return CGRect(x: spot.centerX + offset.width - d / 2, y: spot.centerY - offset.height - d / 2, width: d, height: d)
    }

    /// Takes the mouse-down when it starts a drag of the flame: not on the x, and only while a drag is allowed (S427, S428).
    private func dragBegan() -> Bool {
        guard let spot, dragAllowed(), model.presentation != .hidden else { return false }
        let mouse = NSEvent.mouseLocation
        let onClose = model.closeHovered && (closeButtonRect()?.contains(mouse) ?? false)
        if onClose { return false }
        drag = DesktopFlameDrag(pointer: Self.point(mouse), flame: DesktopPoint(x: spot.centerX, y: spot.centerY), onClose: false)
        return true
    }

    private func dragMoved() {
        guard var current = drag, let center = current.move(to: Self.point(NSEvent.mouseLocation)) else { return }
        drag = current
        flameCenter = Self.clamped(CGPoint(x: center.x, y: center.y))
        place(near: lastPet)
    }

    private func dragEnded() {
        guard let finished = drag else { return }
        drag = nil
        guard case .drag = finished.end(), let center = flameCenter else { return }
        onDrop(center)
    }

    /// The pet's frame at the last `place`, for the window to follow the drag.
    private var lastPet = CGRect.zero

    /// A point kept inside the display it is on: 4 pt from the edges and room above the bottom for the label.
    static func clamped(_ point: CGPoint) -> CGPoint {
        let screens = NSScreen.screens.map { $0.visibleFrame }
        let display = screens.first { $0.contains(point) } ?? screens.min { distance($0, point) < distance($1, point) } ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let clamped = DesktopFlamePosition.clamp(DesktopPoint(x: point.x, y: point.y),
                                                 in: DesktopRect(x: display.minX, y: display.minY, width: display.width, height: display.height))
        return CGPoint(x: clamped.x, y: clamped.y)
    }

    private static func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = r.midX - p.x, dy = r.midY - p.y
        return dx * dx + dy * dy
    }

    private static func rect(_ r: DesktopRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }

    /// Where the flame is while it is away from the pet (AppKit screen coordinates, its centre). Nil: it rests beside the pet.
    private(set) var flameCenter: CGPoint?

    /// Where the helper rests for a pet at `pet`: the side facing the middle of the pet's display, kept on that display.
    func restSpot(near pet: CGRect) -> DesktopHelperSpot {
        if let home = homeCenter { return spotAt(home) }
        func rect(_ r: CGRect) -> DesktopRect { DesktopRect(x: r.minX, y: r.minY, width: r.width, height: r.height) }
        return DesktopHelperPlacement.place(pet: rect(pet), screens: NSScreen.screens.map { rect($0.visibleFrame) }, current: spot?.side)
    }

    /// Where the flame is now, for the cards and the chip to stand beside: its rest by the pet, or where it stayed (S340). The side is the
    /// one facing the middle of its display.
    func spot(near pet: CGRect) -> DesktopHelperSpot {
        guard let center = flameCenter else { return restSpot(near: pet) }
        return spotAt(center)
    }

    /// The spot of a flame centred at `center`: the card side faces the middle of its display.
    private func spotAt(_ center: CGPoint) -> DesktopHelperSpot {
        let screens = NSScreen.screens.map { $0.visibleFrame }
        let display = screens.first { $0.contains(center) } ?? screens.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let side = DesktopFlamePosition.cardSide(at: DesktopPoint(x: center.x, y: center.y),
                                                 display: DesktopRect(x: display.minX, y: display.minY, width: display.width, height: display.height))
        let size = DesktopHelperPlacement.size
        return DesktopHelperSpot(side: side, frame: DesktopRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size))
    }

    /// The flame moves to `center` (0.2 s, none with Reduce Motion), or goes back beside the pet with nil. The ring, the pulse, the x and its
    /// hover area go with it, because they are the window's own.
    func moveFlame(to center: CGPoint?, near pet: CGRect, animated: Bool) {
        flameCenter = center
        place(near: pet, animated: animated)
    }

    /// Where the avatar rests, in screen coordinates (AppKit, origin at the bottom left).
    static func restingPoint(of spot: DesktopHelperSpot) -> CGPoint { CGPoint(x: spot.centerX, y: spot.centerY) }

    /// Where the pointer shows the x: the avatar's resting frame grown by 8 pt on each side, 56 × 56 pt.
    static func closeArea(of resting: CGRect) -> CGRect { resting.insetBy(dx: -8, dy: -8) }

    /// The window's bottom left corner for a flame resting at `spot`.
    static func windowOrigin(for spot: DesktopHelperSpot) -> CGPoint {
        let rest = restingPoint(of: spot)
        let size = DesktopAvatarPose.windowSize
        return CGPoint(x: rest.x - DesktopAvatarPose.rest.x, y: rest.y - (size.height - DesktopAvatarPose.rest.y))
    }

    /// The window's real frame, for tests.
    var windowFrame: CGRect { panel.frame }

    /// Puts the window at the flame: beside the pet, or where it stayed. Called on each state change and while the pet moves.
    func place(near pet: CGRect, animated: Bool = false) {
        lastPet = pet
        let spot = spot(near: pet)
        self.spot = spot
        model.side = spot.side
        // The area moved with the pet: the hover is tested again against the new one.
        pointer.update()
        let size = DesktopAvatarPose.windowSize
        let origin = Self.windowOrigin(for: spot)
        if animated, panel.isVisible, !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.flyDuration
                panel.animator().setFrame(NSRect(origin: origin, size: panel.frame.size), display: true)
            }
        } else {
            panel.setFrameOrigin(origin)
        }
        // The window's coordinates start at its top left.
        func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - origin.x, y: size.height - (point.y - origin.y)) }
        model.petCenter = local(CGPoint(x: pet.midX, y: pet.midY))
        model.petHead = local(CGPoint(x: pet.midX, y: pet.maxY + 10))
    }

    private func setHovered(_ on: Bool) {
        if panel.ignoresMouseEvents != !on { panel.ignoresMouseEvents = !on }
        if model.closeHovered != on { model.closeHovered = on }
    }

    var isVisible: Bool { panel.isVisible }

    /// The avatar pops out of the pet (desktop mode on), or fades in (a request outside the mode, or Reduce Motion).
    func show(near pet: CGRect, popped: Bool) {
        hideTask?.cancel()
        // A flame that comes back shows beside the pet, wherever it ended last time.
        if !panel.isVisible { flameCenter = nil }
        place(near: pet)
        let wasHidden = !panel.isVisible || model.presentation == .hidden
        panel.orderFrontRegardless()
        pointer.start()
        guard wasHidden || popped else { return }
        model.presentation = popped && !reduceMotion ? .popped : .faded
    }

    /// Closes the window for good: hidden at once and its SwiftUI content released, so nothing in it keeps rendering. Tests call this when
    /// they are done, because a flame left up animates for every later test in the same process.
    func close() {
        hideTask?.cancel()
        pointer.stop()
        setHovered(false)
        panel.orderOut(nil)
        panel.contentView = nil
    }

    /// The avatar hops and spins back into the pet, then the window goes. `completion` runs when it has gone.
    func hide(animated: Bool, completion: (() -> Void)? = nil) {
        hideTask?.cancel()
        guard panel.isVisible else { return }
        model.presentation = .hidden
        // The x goes with the avatar, and the window lets clicks through while it hops back: the area is nil now.
        pointer.update()
        let seconds = animated ? DesktopMotionPlan.make(reduceMotion: reduceMotion).disappearSeconds : 0
        guard seconds > 0 else {
            pointer.stop()
            setHovered(false)
            panel.orderOut(nil)
            completion?()
            return
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pointer.stop()
            self.setHovered(false)
            self.panel.orderOut(nil)
            completion?()
        }
    }
}
