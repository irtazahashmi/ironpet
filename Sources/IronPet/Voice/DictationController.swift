import AppKit
import Combine
import IronPetCore
import SwiftUI
import IronPetMacServer

/// System-wide dictation: a global shortcut records in whatever app has focus, the chat's engine transcribes, and the
/// text goes to the focused text field. It owns a second `VoiceController` so the chat's own voice note state is never
/// touched, but the recording and transcription code is the same.
@MainActor
final class DictationController {
    let voice = VoiceController()
    var delivery: DictationDelivery
    /// A short notice: the title and a line below it.
    var onNotice: (String, String) -> Void = { _, _ in }
    /// False while the chat records a voice note, so the two never share the Enter and Esc keys.
    var canStart: () -> Bool = { true }
    private(set) var lastOutcome: DictationOutcome?
    private let bar = DictationBarPanel()
    private var subscription: AnyCancellable?
    private var delivering: Task<Void, Never>?

    init(delivery: DictationDelivery) {
        self.delivery = delivery
        voice.logKind = "dictation"
        voice.onTranscript = { [weak self] text in self?.deliver(text) }
        voice.onFailure = { [weak self] message, _ in
            self?.voice.discardRetryAudio()
            self?.onNotice("Dictation", message)
        }
        bar.attach(voice)
        subscription = voice.$phase.sink { [weak self] phase in
            guard let self else { return }
            if phase == .idle { bar.dismiss() } else { bar.present() }
        }
    }

    /// The dictation shortcut to register: nil when voice notes are off or the shortcut is cleared.
    nonisolated static func hotkey(in config: Config) -> String? {
        guard config.voice.enabled, !config.hotkeys.dictation.isEmpty else { return nil }
        return config.hotkeys.dictation
    }

    /// The shortcut went down. A second press stops the recording and sends it.
    func shortcutPressed(_ kind: VoiceController.Source = .microphone) {
        if voice.isBusy {
            voice.shortcutPressed(kind)
        } else if canStart() {
            voice.start(kind)
        }
    }

    /// Settings turned voice notes off, or ironpet is quitting.
    func cancel() {
        delivering?.cancel()
        voice.cancel()
    }

    /// Puts a finished transcript where the user is typing, and says so when it went to the clipboard instead.
    func deliver(_ text: String) {
        delivering = Task { [weak self] in
            guard let self else { return }
            let outcome = await delivery.deliver(text)
            lastOutcome = outcome
            if let notice = Self.notice(for: outcome) { onNotice("Dictation", notice) }
        }
    }

    static func notice(for outcome: DictationOutcome) -> String? {
        switch outcome {
        case .inserted, .pasted: nil
        case .copied(.secureField): "That is a password field, so nothing was typed. The text is on your clipboard."
        case .copied(.noField): "No text field has focus. The text is on your clipboard."
        case .copied(.noAccess): "Allow ironpet under Privacy & Security → Accessibility to type into other apps. The text is on your clipboard."
        case .copied(.pasteBlocked): "That app did not take the text. It is on your clipboard."
        }
    }
}

extension DictationFocus {
    var field: DictationField? {
        if case .field(let field) = self { field } else { nil }
    }
}

/// Where the user left the bar, as fractions of the free space inside one screen's visible frame. Fractions keep the
/// spot sensible when that screen changes size, and the clamp keeps it on screen when it is gone.
struct DictationBarPosition: Codable, Equatable {
    /// `NSScreenNumber` of the screen the bar was dragged on. Nil when unknown.
    var screen: UInt32?
    /// 0 is the left edge of the visible frame and 1 the right edge, with the bar fully inside.
    var x: Double
    /// 0 is the bottom edge of the visible frame and 1 the top edge, with the bar fully inside.
    var y: Double

    private static let key = "dictationBarPosition"

    static func load(from defaults: UserDefaults = .standard) -> DictationBarPosition? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(DictationBarPosition.self, from: $0) }
    }

    static func save(_ position: DictationBarPosition?, to defaults: UserDefaults = .standard) {
        if let position, let data = try? JSONEncoder().encode(position) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    init(screen: UInt32?, x: Double, y: Double) {
        self.screen = screen
        self.x = x
        self.y = y
    }

    /// The fractions for a bar whose bottom left corner is `origin` inside `area`.
    init(origin: CGPoint, in area: CGRect, size: CGSize, screen: UInt32?) {
        self.screen = screen
        x = Self.fraction(origin.x - area.minX, of: area.width - size.width)
        y = Self.fraction(origin.y - area.minY, of: area.height - size.height)
    }

    private static func fraction(_ offset: CGFloat, of room: CGFloat) -> Double {
        room > 0 ? Double(min(max(offset / room, 0), 1)) : 0.5
    }
}

/// The recording bar over other apps. It never takes focus, so the field being dictated into keeps the cursor. It
/// opens at the bottom middle of the screen, the user can drag it, and it reopens where they left it.
final class DictationBarPanel: NSPanel {
    private static let size = DictationPill.size
    /// The gap between the bar and the bottom of the visible frame at the default spot.
    private static let bottomMargin: CGFloat = 12
    private var host: NSHostingController<DictationPill>?
    private let defaults: UserDefaults
    /// Where the panel and the pointer were when the drag began.
    private var dragStart: (origin: CGPoint, pointer: CGPoint)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func attach(_ voice: VoiceController) {
        let pill = DictationPill(voice: voice,
                                 onDrag: { [weak self] in self?.drag() },
                                 onDragEnd: { [weak self] in self?.endDrag() },
                                 onReset: { [weak self] in self?.resetPosition() })
        let host = NSHostingController(rootView: pill)
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        contentViewController = host
        setContentSize(Self.size)
        self.host = host
    }

    /// Shows the bar at the saved spot, or at the bottom middle of the screen under the mouse.
    func present() {
        guard !isVisible else { return }
        dragStart = nil
        let saved = DictationBarPosition.load(from: defaults)
        let screen = saved?.screen.flatMap { id in NSScreen.screens.first { $0.displayID == id } }
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        setFrame(CGRect(origin: Self.origin(saved: saved, in: area), size: Self.size), display: true)
        orderFrontRegardless()
    }

    func dismiss() { orderOut(nil) }

    /// Forgets the dragged spot and moves the bar back to the bottom middle.
    func resetPosition() {
        DictationBarPosition.save(nil, to: defaults)
        guard isVisible else { return }
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? .zero
        setFrameOrigin(Self.origin(saved: nil, in: area))
    }

    /// Moves the panel with the pointer. The pointer is read in screen coordinates because the panel moves under it.
    private func drag() {
        let pointer = NSEvent.mouseLocation
        let start = dragStart ?? (frame.origin, pointer)
        dragStart = start
        setFrameOrigin(CGPoint(x: start.origin.x + pointer.x - start.pointer.x,
                               y: start.origin.y + pointer.y - start.pointer.y))
    }

    private func endDrag() {
        guard dragStart != nil, let screen else { return }
        dragStart = nil
        let area = screen.visibleFrame
        let position = DictationBarPosition(origin: frame.origin, in: area, size: Self.size, screen: screen.displayID)
        DictationBarPosition.save(position, to: defaults)
        setFrameOrigin(Self.origin(saved: position, in: area))
    }

    /// The bottom left corner for the bar inside `area`: the saved spot clamped to the area, or the bottom middle.
    static func origin(saved: DictationBarPosition?, in area: CGRect, size: CGSize = DictationBarPanel.size) -> CGPoint {
        guard let saved else {
            return CGPoint(x: area.midX - size.width / 2, y: area.minY + bottomMargin)
        }
        let x = area.minX + CGFloat(min(max(saved.x, 0), 1)) * max(area.width - size.width, 0)
        let y = area.minY + CGFloat(min(max(saved.y, 0), 1)) * max(area.height - size.height, 0)
        return CGPoint(x: x, y: y)
    }
}

private extension NSScreen {
    var displayID: UInt32? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
