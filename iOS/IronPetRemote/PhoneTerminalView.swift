import IronPetKit
import SwiftTerm
import SwiftUI
import UIKit

private struct TerminalChannelFactoryKey: EnvironmentKey {
    static let defaultValue: (@Sendable () -> any TerminalChannel)? = nil
}

extension EnvironmentValues {
    /// Opens the terminal socket instead of the paired Mac's. The demo sets it, because it has no Mac.
    var terminalChannelFactory: (@Sendable () -> any TerminalChannel)? {
        get { self[TerminalChannelFactoryKey.self] }
        set { self[TerminalChannelFactoryKey.self] = newValue }
    }
}

/// The `Terminal` card of a dashboard on the phone: SwiftTerm's `TerminalView` drawing the bytes the Mac's process writes, with what
/// the person types going back. A command that is not approved never gets here, and the Mac refuses it too.
struct PhoneTerminalCard: View {
    @State private var model: PhoneTerminalModel
    let scale: CGFloat
    let height: CGFloat

    init(dashboard: String, node: DashboardNode, client: IronPetClient, makeChannel: (@Sendable () -> any TerminalChannel)? = nil) {
        _model = State(initialValue: PhoneTerminalModel(dashboard: dashboard, command: node.command ?? [], makeChannel: { makeChannel?() ?? client.openTerminalChannel() }))
        self.scale = 1
        self.height = node.height.map { CGFloat($0) } ?? 320
    }

    var body: some View {
        ZStack {
            PhoneTerminalRepresentable(model: model, scale: scale)
            if let notice = model.notice {
                VStack(spacing: 6) {
                    Label(notice, systemImage: "terminal").font(.system(size: 13 * scale, weight: .semibold)).multilineTextAlignment(.center)
                    Text(model.command.joined(separator: " ")).font(.system(size: 12 * scale, design: .monospaced)).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.85))
                .foregroundStyle(.white)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("terminal-notice")
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("dashboard-terminal")
    }
}

struct PhoneTerminalRepresentable: UIViewRepresentable {
    let model: PhoneTerminalModel
    let scale: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> PhoneTerminalUIView {
        let view = PhoneTerminalUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        view.terminalDelegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
        context.coordinator.view = view
        view.onAttach = { [model] cols, rows in model.sizeChanged(cols: cols, rows: rows) }
        model.onOutput = { [weak view] data in view?.output(data) }
        return view
    }

    func updateUIView(_ view: PhoneTerminalUIView, context: Context) {
        let size = 12 * scale
        if abs(view.font.pointSize - size) > 0.01 { view.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular) }
    }

    static func dismantleUIView(_ view: PhoneTerminalUIView, coordinator: Coordinator) { coordinator.model.close() }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let model: PhoneTerminalModel
        weak var view: PhoneTerminalUIView?

        init(model: PhoneTerminalModel) { self.model = model }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated {
                // The grid of the 320 x 320 starting frame is not the card's. The process would start at that size and draw its first
                // screen for it. The view is in a window once SwiftUI has laid it out.
                guard source.window != nil else { return }
                // What the process drew for the old size is wrong for the new one, and the process draws the whole screen again after
                // the resize, so the phone starts that screen empty.
                if model.hasSize { DispatchQueue.main.async { [weak view] in view?.clearScreen() } }
                model.sizeChanged(cols: newCols, rows: newRows)
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { model.send(Data(data)) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) { UIPasteboard.general.string = String(data: content, encoding: .utf8) }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// SwiftTerm's `TerminalView` with the two things the phone needs that it does not do itself.
///
/// Scrolling: SwiftTerm 1.11 is a `UIScrollView` but never moves its buffer when the content offset changes, and it puts the offset back
/// at the bottom after every output chunk, so a swipe does nothing. The scroll view's own pan is off and a pan of ours moves the buffer
/// by lines. The buffer keeps the position of a person who scrolled up, and follows the output while the person is at the bottom.
///
/// Keyboard: the key bar's keyboard button swaps the letter keyboard for the panel of extra keys. It never lowers the keyboard, so
/// the panel and the bar stay up. A tap on the button now lowers all of it, and tapping the terminal brings the letter keyboard back.
/// Touching and holding the button still switches to the extra keys.
final class PhoneTerminalUIView: TerminalView, UIGestureRecognizerDelegate {
    private let scrollPan = UIPanGestureRecognizer()
    private var carried: CGFloat = 0
    private var boundsObservation: NSKeyValueObservation?
    private weak var outerScroll: UIScrollView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isScrollEnabled = false
        scrollPan.addTarget(self, action: #selector(panned(_:)))
        scrollPan.delegate = self
        addGestureRecognizer(scrollPan)
        observeAccessory()
        patchKeyboardButton()
        // SwiftTerm starts with a clear background and fills each draw with it, which erases nothing, so a row drawn narrower than before
        // keeps the pixels of the old one. An opaque background makes each draw start from an empty screen.
        nativeBackgroundColor = .black
        // A steady block: SwiftTerm animates a blinking cursor without end, which keeps the app from ever being idle for a UI test.
        // A program that asks for another cursor shape still gets it.
        feed(byteArray: ArraySlice(Array("\u{1B}[2 q".utf8)))
    }

    /// The rows on screen, so VoiceOver and the UI tests read what the card shows. SwiftTerm exposes nothing of its own.
    override var accessibilityValue: String? {
        get {
            let terminal = getTerminal()
            return (0..<terminal.rows).compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }.joined(separator: "\n")
        }
        set {}
    }

    // MARK: Scrolling

    /// The height of one row, which is the distance a finger moves for one line of scrollback.
    private var rowHeight: CGFloat { max(1, ceil(font.lineHeight)) }

    /// Moves the view by `points` of finger travel: positive points, a finger moving down, show older lines. Returns the lines moved.
    @discardableResult
    func scroll(byPoints points: CGFloat) -> Int {
        carried += points
        let lines = Int(carried / rowHeight)
        carried -= CGFloat(lines) * rowHeight
        if lines > 0 { scrollUp(lines: lines) } else if lines < 0 { scrollDown(lines: -lines) }
        if lines != 0 { showScrolledRows() }
        return lines
    }

    /// SwiftTerm draws the rows at the content offset, and many of its own events (a scroll, output, a new size, the keyboard) put the
    /// offset back at the bottom, so the rows on screen can differ from the ones the buffer shows. This sets the offset to the top
    /// visible row, one row height per line. The row height is the content height over the buffer's lines, and the buffer has
    /// `yDisp / scrollPosition` lines above its last screen. It changes nothing when the offset is right already.
    func syncOffset(force: Bool = false) {
        let terminal = getTerminal()
        let top = terminal.getTopVisibleRow()
        var target: CGFloat = 0
        if top > 0 {
            let position = scrollPosition
            guard position > 0 else { return }
            let lines = Int((Double(top) / position).rounded()) + terminal.rows
            target = CGFloat(top) * contentSize.height / CGFloat(lines)
        }
        guard force || abs(contentOffset.y - target) > 0.5 else { return }
        contentOffset = CGPoint(x: 0, y: target)
        // The old rows stay in the layer's bitmap and the new ones are drawn over them, so the bitmap starts empty.
        layer.contents = nil
        setNeedsDisplay(bounds)
    }

    private func showScrolledRows() { syncOffset(force: true) }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncOffset()
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: carried = 0
        case .changed:
            let y = pan.translation(in: self).y
            pan.setTranslation(.zero, in: self)
            scroll(byPoints: y)
        default: break
        }
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === scrollPan else { return super.gestureRecognizerShouldBegin(gesture) }
        let velocity = scrollPan.velocity(in: self)
        return canScroll && abs(velocity.y) > abs(velocity.x)
    }

    /// Called with the grid once the view is in a window and laid out. SwiftTerm reports a size when its frame changes, and the frame
    /// can reach the card's size before the view is in a window, which the coordinator ignores.
    var onAttach: ((_ cols: Int, _ rows: Int) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                layoutIfNeeded()
                let terminal = getTerminal()
                onAttach?(terminal.cols, terminal.rows)
            }
        }
        // The dashboard scrolls too. It waits for this pan to fail, which it does at once when the terminal has nothing to scroll.
        var parent = superview
        while let view = parent, !(view is UIScrollView) { parent = view.superview }
        if let outer = parent as? UIScrollView, outer !== outerScroll {
            outer.panGestureRecognizer.require(toFail: scrollPan)
            outerScroll = outer
        }
    }

    /// Draws what the process wrote. SwiftTerm moves the view to the bottom on every output, so a view the person scrolled up goes
    /// back to the line it showed.
    func output(_ data: Data) {
        // `scrollPosition` is 0 for a buffer with no scrollback yet, which is not a view the person scrolled up.
        let held = canScroll && scrollPosition < 1 ? getTerminal().getTopVisibleRow() : nil
        feed(byteArray: ArraySlice([UInt8](data)))
        if let held {
            let moved = getTerminal().getTopVisibleRow() - held
            if moved > 0 { scrollUp(lines: moved) }
        }
        syncOffset()
    }

    /// Erases the screen and the scrollback. The process draws its screen again after a resize.
    func clearScreen() {
        feed(byteArray: ArraySlice(Array("\u{1B}[H\u{1B}[2J\u{1B}[3J".utf8)))
    }

    // MARK: Keyboard

    /// The key bar rebuilds its buttons whenever its size changes, so the keyboard button is patched after each rebuild.
    private func observeAccessory() {
        guard let accessory = inputAccessoryView else { return }
        // The notification comes after the key bar finished rebuilding its buttons, so no touch reaches an unpatched button.
        boundsObservation = accessory.observe(\.bounds, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.patchKeyboardButton() }
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        patchKeyboardButton()
        return result
    }

    private func patchKeyboardButton() {
        guard let accessory = inputAccessoryView else { return }
        for button in Self.buttons(in: accessory) {
            // SwiftTerm wires the button to its toggle on touch down.
            let actions = button.actions(forTarget: accessory, forControlEvent: .touchDown) ?? []
            guard actions.contains("toggleInputKeyboard:") else { continue }
            button.removeTarget(accessory, action: nil, for: .touchDown)
            button.accessibilityIdentifier = "terminal-keyboard-dismiss"
            button.accessibilityLabel = "Hide keyboard"
            button.accessibilityHint = "Touch and hold for the extra keys"
            button.addAction(UIAction { [weak self] _ in self?.dismissKeyboard() }, for: .touchUpInside)
            // The extra keys panel stays reachable: a long press does what SwiftTerm's button did.
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(heldKeyboardButton(_:)))
            button.addGestureRecognizer(hold)
        }
    }

    @objc private func heldKeyboardButton(_ hold: UILongPressGestureRecognizer) {
        guard hold.state == .began, let accessory = inputAccessoryView, let button = hold.view else { return }
        accessory.perform(NSSelectorFromString("toggleInputKeyboard:"), with: button)
    }

    /// A `UIInputView` keeps its subviews inside content views, so the buttons are not direct children.
    static func buttons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { ($0 as? UIButton).map { [$0] } ?? buttons(in: $0) }
    }

    func dismissKeyboard() {
        // The next focus starts with the letter keyboard, not the extra keys panel.
        if inputView != nil {
            inputView = nil
            reloadInputViews()
        }
        _ = resignFirstResponder()
        syncOffset()
    }
}
