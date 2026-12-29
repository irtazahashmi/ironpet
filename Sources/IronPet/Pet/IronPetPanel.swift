import AppKit
import IronPetCore
import IronPetMacServer
import SwiftUI

/// The one ironpet window: chat, agents, alerts, tasks, transcripts, actions and automations in a floating
/// panel with a sidebar. It opens where the user last left it, at the size they gave it, and is centered the first
/// time. On every section it stays open when you switch apps or open another ironpet window, such as Settings.
/// Esc and the close button close it, and with auto-hide on it hides when another app becomes active and comes back
/// with ironpet. On Chat, Esc stops a running turn first, ⌘V pastes an image and ⌘F finds.
final class IronPetPanel: NSPanel {
    static let title = "ironpet"
    static let minimumSize = CGSize(width: 720, height: 480)
    private static let sizeKey = "ironpetWindowSize"
    static let defaultFrameKey = "ironpetWindowFrame"
    private let frameKey: String
    var onVisibilityChange: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    /// Whether `window.autoHide` is on. Read each time ironpet loses focus, so a change applies without a restart.
    var autoHideEnabled: () -> Bool = { false }
    /// ironpet's own window or region capture is running.
    var isCapturing: () -> Bool = { false }
    /// The window was hidden because another app became active, and comes back when ironpet is activated again.
    private(set) var autoHidden = false
    private let model: IronPetWindowModel
    /// The chat the window shows now: the selected pet's. Paste, find, Esc, file drags and the voice-busy check all follow it.
    private let sessionProvider: () -> ChatViewModel?
    private var session: ChatViewModel? { sessionProvider() }
    private var observers: [NSObjectProtocol] = []
    /// Builds the SwiftUI content again after `releaseContent()`.
    private var makeHost: () -> NSViewController = { NSViewController() }

    init<Content: View>(model: IronPetWindowModel, session: ChatViewModel?, selectedSession: (() -> ChatViewModel?)? = nil,
                        frameKey: String = IronPetPanel.defaultFrameKey, content: Content) {
        self.frameKey = frameKey
        self.model = model
        sessionProvider = selectedSession ?? { session }
        // A titled window with a transparent, title-less bar: native resizing from every edge and corner, and the
        // standard close, minimize and zoom buttons over the sidebar.
        super.init(contentRect: CGRect(origin: .zero, size: Self.savedSize),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = Self.title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .windowBackgroundColor
        // A normal window that other apps can cover; `window.keepOnTop` belongs to the pet and its bubbles.
        level = .normal
        collectionBehavior = [.managed, .participatesInCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        hasShadow = true
        minSize = Self.minimumSize
        let rootView = content.ignoresSafeArea()
        makeHost = {
            let host = NSHostingController(rootView: rootView)
            host.sizingOptions = []
            return host
        }
        contentViewController = makeHost()
        setContentSize(Self.savedSize)
        centerWindowButtons()
        model.findInChat = { [weak self] in self?.revealFind() }
        OwnWindowRegistry.shared.register(self, name: DesktopOwnWindows.label, role: .covering, hide: { [weak self] in self?.autoHide() })
        let center = NotificationCenter.default
        observers = [
            // AppKit puts the title bar back to its normal height on resize and on becoming key.
            center.addObserver(forName: NSWindow.didResizeNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.centerWindowButtons() } // queue: .main
            },
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.centerWindowButtons() } // queue: .main
            },
            // Minimizing hides the window without closing it; tell the pet, as close() does.
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onVisibilityChange?(false) }
            },
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onVisibilityChange?(true) }
            },
            center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    UserDefaults.standard.set(NSStringFromSize(self.frame.size), forKey: Self.sizeKey)
                    self.saveFrame()
                }
            },
            center.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveFrame() }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appResignedActive() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appBecameActive() }
            },
        ]
    }

    /// Another app became active. With auto-hide on the window hides on every section; otherwise it stays open.
    private func appResignedActive() {
        guard isVisible else { return }
        if autoHideEnabled() {
            if Self.shouldAutoHide(self, dragging: session?.fileDragActive == true, capturing: isCapturing(),
                                   voiceBusy: session?.voiceBusy == true) { autoHide() }
            return
        }
    }

    /// Hides the window like Esc does, keeping its section, chat, draft and frame, and remembers to bring it back.
    func autoHide() {
        close()
        autoHidden = true
    }

    /// ironpet is the active app again: bring back a window that auto-hide hid, where it was. A window closed with
    /// Esc or a close button is not brought back.
    private func appBecameActive() {
        guard autoHidden, !isCapturing() else { return }
        show()
    }

    /// Whether losing focus to another app should hide the window now. A sheet or modal panel of ironpet's own
    /// (alert, open panel, approval), a file drag onto the chat, a running capture and a busy voice controller
    /// (recording, or transcribing until the text lands in the composer) keep it open.
    static func shouldAutoHide(_ panel: NSWindow, dragging: Bool, capturing: Bool, voiceBusy: Bool = false) -> Bool {
        if dragging || capturing || voiceBusy { return false }
        if panel.attachedSheet != nil || NSApp.modalWindow != nil { return false }
        return !(panel.childWindows ?? []).contains { $0.isVisible }
    }

    /// Resizes the title bar so the close, minimize and zoom buttons sit in the middle of the section headers. AppKit
    /// keeps the buttons a fixed distance above the bottom of the bar, so the bar is as tall as the header's half
    /// height plus that distance. The buttons' own frames are not touched.
    func centerWindowButtons() {
        guard let button = standardWindowButton(.closeButton), let bar = button.superview?.superview,
              let host = bar.superview else { return }
        let height = PageHeaderMetrics.height / 2 + button.convert(button.bounds, to: bar).midY
        let frame = CGRect(x: bar.frame.minX, y: host.bounds.height - height, width: bar.frame.width, height: height)
        if bar.frame != frame { bar.frame = frame }
    }

    private static var savedSize: CGSize {
        guard let saved = UserDefaults.standard.string(forKey: sizeKey) else { return CGSize(width: 820, height: 600) }
        let size = NSSizeFromString(saved)
        return CGSize(width: max(size.width, minimumSize.width), height: max(size.height, minimumSize.height))
    }

    /// The rows the sidebar shows; ⌘1 to ⌘9 index into this list.
    private var sidebarSections: [IronPetSection] {
        model.sidebarRows(IronPetSection.shown(chat: session != nil, transcripts: true, automations: true,
                                               agents: model.agentsTracked, time: model.timeShown))
    }

    private var onChat: Bool { session != nil && model.section == .chat }

    override var canBecomeKey: Bool { true }

    /// The new key window is only known once AppKit has finished moving focus.
    override func resignKey() {
        super.resignKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, isVisible else { return }
            if !NSApp.isActive, autoHideEnabled() { appResignedActive() }
        }
    }

    /// Intercepts ⌘V when the pasteboard holds an image or text over the paste limit; other text paste stays with the field.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let characters = event.charactersIgnoringModifiers
        if !ShortcutKeys.suspended, let action = PanelShortcuts.action(characters: characters, flags: flags,
                                                                      config: SettingsAPI.live.config, onChat: onChat) {
            switch action {
            case .paste: if attachPaste() { return true }
            case .find: if isKeyWindow { revealFind(); return true }
            case .actionPicker: if isKeyWindow { model.toggleActionPicker(); return true }
            case .toggleSidebar, .sidebarRow: if isKeyWindow, runSidebarShortcut(flags: flags, characters: characters) { return true }
            case .textBigger: if isKeyWindow, runTextSizeShortcut(flags: flags, characters: characters) { return true }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The key of "Make text bigger" also increases the text size without Shift, so on US keyboards ⌘= works as well as ⌘+. It follows
    /// the row in Settings → Keyboard shortcuts.
    func runTextSizeShortcut(flags: NSEvent.ModifierFlags, characters: String?, settings: SettingsAPI? = nil) -> Bool {
        let config = (settings ?? .live).config
        guard PanelShortcuts.action(characters: characters, flags: flags, config: config, onChat: false) == .textBigger else { return false }
        TextSizeMenu.increase(settings)
        return true
    }

    /// Attaches what the general pasteboard holds when it must not reach the text field. Also used by Edit > Paste.
    @discardableResult
    func attachPaste() -> Bool {
        guard onChat, let session else { return false }
        let saved = PasteIntake.importPaste(.general)
        guard !saved.isEmpty else { return false }
        session.attach(saved)
        return true
    }

    /// ⌃⌘S collapses or expands the sidebar; ⌘1 to ⌘9 select the Nth row, in either state. Both follow Settings → Keyboard shortcuts.
    /// Returns whether it handled the key.
    func runSidebarShortcut(flags: NSEvent.ModifierFlags, characters: String?) -> Bool {
        let config = SettingsAPI.live.config
        switch PanelShortcuts.action(characters: characters, flags: flags, config: config, onChat: false) {
        case .toggleSidebar:
            model.toggleSidebar()
            return true
        case .sidebarRow:
            guard let target = IronPetSection.forShortcut(characters, pressed: KeyCombo.Modifiers(flags),
                                                          configured: KeyboardShortcuts.sidebarModifiers(in: config), in: sidebarSections)
            else { return false }
            model.section = target
            return true
        default:
            return false
        }
    }

    /// The keys of "Stop the reply, or close the window" when they are not Esc, so Esc no longer does it and the new keys do.
    private var customStopKeys: KeyCombo? {
        guard let combo = KeyboardShortcuts.combo(for: "chat.stopOrClose", in: SettingsAPI.live.config) else { return nil }
        return combo == KeyCombo(modifiers: [], key: "escape") ? nil : combo
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isKeyWindow, !ShortcutKeys.suspended, let keys = customStopKeys, keys.matches(event) {
            stopOrClose()
            return
        }
        super.sendEvent(event)
    }

    /// Esc, unless Settings → Keyboard shortcuts moved it to other keys or turned it off.
    override func cancelOperation(_ sender: Any?) {
        if model.actionPickerOpen {
            model.actionPickerOpen = false
            return
        }
        guard !ShortcutKeys.suspended, KeyboardShortcuts.combo(for: "chat.stopOrClose", in: SettingsAPI.live.config)
            == KeyCombo(modifiers: [], key: "escape") else { return }
        stopOrClose()
    }

    /// On Chat, the key stops a running turn first, like the stop button; only an idle chat closes.
    private func stopOrClose() {
        guard onChat, let session else { return close() }
        if session.dismissSlash() { return }
        if session.findOpen {
            dismissFind()
            return
        }
        if session.isSpeaking {
            session.stopSpeech()
            return
        }
        if session.isRunning { session.stop() } else { close() }
    }

    override func close() {
        autoHidden = false
        let wasVisible = isVisible
        super.close()
        guard wasVisible else { return }
        onVisibilityChange?(false)
        onClose?()
        // A closed window keeps its whole view graph and layer backing stores otherwise (tens of megabytes). The models
        // behind it (chat, draft, section, size) live outside it, so opening it again rebuilds the same state.
        // Auto-hide keeps it (it sets `autoHidden` right after `close()`), so view state such as scroll position survives.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.autoHidden else { return }
            self.releaseContent()
        }
    }

    /// Drops the SwiftUI content of a window that is not on screen. `restoreContent()` puts it back.
    func releaseContent() {
        guard !isVisible, !isMiniaturized, contentViewController != nil else { return }
        let saved = frame
        contentViewController = nil
        setFrame(saved, display: false)
    }

    /// Builds the content again when the window was closed and released it.
    func restoreContent() {
        guard contentViewController == nil else { return }
        let saved = frame
        contentViewController = makeHost()
        setFrame(saved, display: false)
        centerWindowButtons()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        restoreContent()
        super.makeKeyAndOrderFront(sender)
    }

    /// Opens the window where the user left it, pulled onto a connected screen when its display is gone, or centered
    /// on the main screen the first time. Stays where it is when already open, and after an auto-hide.
    func show() {
        let keepFrame = autoHidden
        autoHidden = false
        if !isVisible, !keepFrame {
            setFrame(Self.placement(saved: savedFrame, size: Self.savedSize, screens: NSScreen.screens.map(\.visibleFrame),
                                    main: NSScreen.main?.visibleFrame ?? .zero), display: true)
        }
        makeKeyAndOrderFront(nil)
        onVisibilityChange?(true)
    }

    /// Where the window opens. `screens` and `main` are visible frames. Without a saved frame the window is centered on
    /// `main`. A saved frame stays as it is when it fits inside a screen; otherwise it shrinks to the screen it overlaps
    /// most (or `main`) and moves inside it.
    static func placement(saved: CGRect?, size: CGSize, screens: [CGRect], main: CGRect) -> CGRect {
        guard let saved else {
            let fit = fitted(size, in: main)
            return CGRect(x: main.midX - fit.width / 2, y: main.midY - fit.height / 2, width: fit.width, height: fit.height)
        }
        let screen = screens.max { overlap(saved, $0) < overlap(saved, $1) }.flatMap { overlap(saved, $0) > 0 ? $0 : nil } ?? main
        let fit = fitted(saved.size, in: screen)
        // A window the user left flush against an edge reopens there, not 8 pt in.
        if fit == saved.size, screen.contains(saved) { return saved }
        let x = min(max(saved.minX, screen.minX + 8), screen.maxX - fit.width - 8)
        let y = min(max(saved.minY, screen.minY + 8), screen.maxY - fit.height - 8)
        return CGRect(x: x, y: y, width: fit.width, height: fit.height)
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }

    private var savedFrame: CGRect? {
        guard let text = UserDefaults.standard.string(forKey: frameKey) else { return nil }
        let rect = NSRectFromString(text)
        return rect.width > 0 && rect.height > 0 ? rect : nil
    }

    /// Remembers the frame. A closed window is skipped: its frame is not one the user gave it.
    func saveFrame() {
        guard isVisible else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: frameKey)
    }

    static func fitted(_ size: CGSize, in screen: CGRect) -> CGSize {
        CGSize(width: max(minimumSize.width, min(size.width, screen.width - 16)),
               height: max(minimumSize.height, min(size.height, screen.height - 16)))
    }

    /// Draws the window's own contents to a PNG, for tests; needs no screen-recording permission.
    func snapshot(to url: URL) -> Bool {
        guard let view = contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    // MARK: Chat focus

    /// Opens the find bar and moves focus into its field. Cmd-F calls this; tests call it directly because a
    /// test process has no key window.
    func revealFind() {
        guard let session else { return }
        session.findOpen = true
        session.findFocusTick += 1
        focusFind()
    }

    /// Closes the find bar and returns focus to the composer. Esc and the bar's close button both come here.
    /// The bar leaves the view tree on the next update, and that can hand focus to the window, so retry
    /// until the composer holds it.
    func dismissFind() {
        session?.findOpen = false
        refocusInput()
    }

    var composerHasFocus: Bool {
        guard let field = contentView.flatMap(Self.firstTextInput), let responder = firstResponder else { return false }
        return responder === field || (field as? NSTextField)?.currentEditor() === responder
    }

    private func refocusInput(attempt: Int = 0) {
        guard isKeyWindow || attempt == 0 else { return }
        if !composerHasFocus { focusInput() }
        guard attempt < 10 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.session?.findOpen == false else { return }
            self.refocusInput(attempt: attempt + 1)
        }
    }

    /// SwiftUI's FocusState only applies on first appearance; the window is reused, so focus the text view directly.
    func focusInput() {
        guard let field = contentView.flatMap(Self.firstTextInput) else { return }
        makeFirstResponder(field)
    }

    /// Moves focus to the find field and selects its text. The bar enters the view tree on the next SwiftUI update,
    /// so retry briefly until the field exists. `FocusState` alone loses to the composer, which keeps first responder.
    private func focusFind(attempt: Int = 0) {
        // Esc during the retries closes the bar; do not pull focus back to a field that is going away.
        guard session?.findOpen == true else { return }
        if let field = contentView.flatMap({ Self.findField(in: $0) }) {
            makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        } else if attempt < 30 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.focusFind(attempt: attempt + 1) }
        }
    }

    private static func findField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, !field.isHidden, field.placeholderString == FindBar.placeholder { return field }
        for sub in view.subviews { if let found = findField(in: sub) { return found } }
        return nil
    }

    /// The composer found by the last walk of the view tree. Kept so a caller that asks on every tick does not walk it again.
    private weak var cachedComposer: NSView?

    /// The composer's frame in screen coordinates, or nil when the window shows no text input.
    var composerScreenFrame: CGRect? {
        if cachedComposer?.window !== self { cachedComposer = contentView.flatMap(Self.firstTextInput) }
        guard let field = cachedComposer, !field.isHiddenOrHasHiddenAncestor else { return nil }
        return convertToScreen(field.convert(field.bounds, to: nil))
    }

    private static func firstTextInput(in view: NSView) -> NSView? {
        if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
        if let field = view as? NSTextField, field.isEditable, field.placeholderString != FindBar.placeholder { return field }
        for sub in view.subviews { if let found = firstTextInput(in: sub) { return found } }
        return nil
    }
}
