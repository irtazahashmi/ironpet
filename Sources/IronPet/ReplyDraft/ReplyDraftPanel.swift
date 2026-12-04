import AppKit
import Combine
import IronPetCore
import IronPetKit
import SwiftUI

/// The draft, with the tone dropdown, inline editing, Insert, Edit and Discard. The panel stays non-activating until the user
/// clicks into the draft box to tweak it, so custom button styles keep Insert clearly primary and every control responds on the
/// first click.
struct ReplyDraftView: View {
    @ObservedObject var controller: ReplyDraftController
    /// Opens the window that edits the tone prompt of the kind.
    var editTone: (ReplyKind) -> Void = { _ in }
    @State private var editingDraft = false

    nonisolated static let defaultWidth: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch controller.state {
            case .idle:
                EmptyView()
            case .reading:
                readingBody
            case .drafting:
                headerBar
                divider
                draftingBody
            case .message(let text):
                messageBody(text)
            case .ready:
                headerBar
                divider
                readyBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply draft")
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
    }

    /// Consistent top bar across drafting and ready: tone selector, quick edit-tone button, and close. Dragging anywhere on the
    /// bar background moves the panel.
    private var headerBar: some View {
        HStack(spacing: 6) {
            toneMenu
            editToneButton
            Spacer(minLength: 8)
            closeButton(help: controller.state == .drafting ? "Cancel" : "Discard")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    /// Dropdown picker for Default / Slack / Email, styled cleanly so it stays crisp in a non-activating panel.
    private var toneMenu: some View {
        Menu {
            ForEach(ReplyKind.allCases, id: \.self) { kind in
                Button { controller.choose(kind) } label: {
                    if controller.kind == kind {
                        Label(kind.label, systemImage: SharedSymbols.allow)
                    } else {
                        Text(kind.label)
                    }
                }
            }
        } label: {
            Label(controller.kind.label, systemImage: Self.toneSymbol(controller.kind))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
        .pointerCursor()
        .help("Choose reply tone")
        .accessibilityLabel("Tone: \(controller.kind.label)")
    }

    private var editToneButton: some View {
        Button { editTone(controller.kind) } label: {
            Image(systemName: "pencil")
                .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(ReplyIconButtonStyle())
        .help("Edit \(controller.kind.label) tone prompt")
        .accessibilityLabel("Edit \(controller.kind.label) tone prompt")
    }

    private func closeButton(help: String) -> some View {
        Button { controller.discard() } label: {
            Image(systemName: SharedSymbols.deny)
                .font(.system(size: 9.5, weight: .bold))
        }
        .buttonStyle(ReplyCloseButtonStyle())
        .keyboardShortcut(.cancelAction)
        .help(help)
        .accessibilityLabel(help)
    }

    private var readingBody: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Reading conversation…")
                    .font(.system(size: 13, weight: .semibold))
                Text("Only the active window is read.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            closeButton(help: "Cancel")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var draftingBody: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(draftingTitle)
                    .font(.system(size: 13, weight: .medium))
                Text("Nothing is sent automatically.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var draftingTitle: String {
        switch controller.kind {
        case .other: return "Writing a reply…"
        case .chat: return "Writing a chat reply…"
        case .email: return "Writing an email reply…"
        case .document: return "Writing text…"
        }
    }

    private var readyBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            DraftTextEditor(text: $controller.draftText, isFocused: $editingDraft)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(editingDraft ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.09), lineWidth: 1))
                .accessibilityLabel("Draft reply text")

            HStack(spacing: 8) {
                Button("Discard") { controller.discard() }
                    .buttonStyle(ReplyGhostButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 8)
                Button { controller.edit() } label: {
                    Label("Edit", systemImage: "bubble.left")
                }
                .buttonStyle(ReplySecondaryButtonStyle())
                .help("Open in chat to refine this draft")
                Button { controller.insert() } label: {
                    Label("Insert", systemImage: "return")
                }
                .buttonStyle(ReplyPrimaryButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help("Insert into the message field (⌘↩ · nothing is sent)")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func messageBody(_ text: String) -> some View {
        let copied = text.hasPrefix("Copied")
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: copied ? "checkmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(copied ? Color.green : Color.secondary)
            Text(text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            closeButton(help: "Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    static func toneSymbol(_ kind: ReplyKind) -> String {
        switch kind {
        case .other: return "sparkles"
        case .chat: return "number"
        case .email: return "envelope"
        case .document: return "doc.text"
        }
    }
}

// MARK: Button styles that stay crisp in a non-activating panel

private struct ReplyPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(configuration.isPressed ? 0.78 : hovering ? 0.92 : 1.0),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

private struct ReplySecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.10 : 0.06),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

private struct ReplyGhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

private struct ReplyIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 26, height: 24)
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.10 : 0.05),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.09)))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

private struct ReplyCloseButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }

    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(configuration.isPressed ? 0.16 : hovering ? 0.10 : 0.05), in: Circle())
                .contentShape(Circle())
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

/// A floating panel that stays non-activating until the user clicks into the draft box to edit it. Clicking Insert returns focus
/// to the target app first when needed, so the edited text always lands in the message field. The user can drag the panel by its
/// background and resize it from any edge or corner.
@MainActor
final class ReplyDraftPanel {
    static let minSize = CGSize(width: 300, height: 64)
    static let maxSize = CGSize(width: 720, height: 600)
    static let maxAutoHeight: CGFloat = 380

    private let controller: ReplyDraftController
    private let toneWindow: ReplyTonePromptWindow
    private var panel: NonActivatingReplyPanel?
    private var layoutChanges: AnyCancellable?
    private var resizeObserver: NSObjectProtocol?
    private var userResized = false

    init(controller: ReplyDraftController, toneWindow: ReplyTonePromptWindow) {
        self.controller = controller
        self.toneWindow = toneWindow
        controller.onVisibility = { [weak self] visible in visible ? self?.show() : self?.hide() }
        controller.onPrepareInsert = { [weak self] target in await self?.prepareInsert(for: target) }
        layoutChanges = controller.$layoutTick
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fit() }
    }

    deinit {
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
    }

    /// A fresh open places the panel next to the message field; transitions while already visible keep where the user put it.
    private func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible {
            userResized = false
            let width = ReplyDraftView.defaultWidth
            let size = CGSize(width: width, height: Self.idealHeight(for: controller.state, width: width))
            let origin = Self.origin(for: size, anchor: controller.anchorFrame)
            panel.setFrame(CGRect(origin: origin, size: size), display: true)
            panel.orderFrontRegardless()
        } else {
            fit()
        }
    }

    /// A state change inside the same press: keeps the panel's top-left corner and respects a size the user dragged to.
    private func fit() {
        guard controller.state != .idle, let panel, panel.isVisible else { return }
        let topLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        let width = panel.frame.width
        let ideal = Self.idealHeight(for: controller.state, width: width)
        let height: CGFloat
        if userResized {
            height = max(panel.frame.height, min(ideal, 200))
        } else {
            height = ideal
        }
        let size = CGSize(width: width, height: height)
        var frame = NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
        if let bounds = screenBounds(for: panel.frame) {
            frame.origin.x = min(max(frame.origin.x, bounds.minX + 8), bounds.maxX - frame.width - 8)
            frame.origin.y = min(max(frame.origin.y, bounds.minY + 8), bounds.maxY - frame.height - 8)
        }
        panel.setFrame(frame, display: true)
    }

    /// If the user clicked into the draft box to edit it, our panel took keyboard focus. Hide the panel and reactivate `target`
    /// before delivering, so Insert writes into the target app's message field instead of our own editor.
    private func prepareInsert(for target: CaptureApp) async {
        guard let panel else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard panel.isKeyWindow || NSApp.isActive || front != target.pid else { return }
        panel.orderOut(nil)
        NSRunningApplication(processIdentifier: target.pid)?.activate()
        for _ in 0..<10 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        try? await Task.sleep(for: .milliseconds(40))
    }

    private func hide() { panel?.orderOut(nil) }

    private func makePanel() -> NonActivatingReplyPanel {
        let panel = NonActivatingReplyPanel(contentRect: CGRect(x: 0, y: 0, width: ReplyDraftView.defaultWidth, height: 110))
        let window = toneWindow
        let host = FirstMouseHostingView(rootView: ReplyDraftView(controller: controller, editTone: { window.show($0) }))
        // Without `sizingOptions = []`, SwiftUI's expanding TextEditor / maxHeight: .infinity inflates the panel to maxSize.
        host.sizingOptions = []
        panel.contentView = host
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.userResized = true }
        }
        return panel
    }

    private func screenBounds(for frame: CGRect) -> CGRect? {
        let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
        return screen?.visibleFrame
    }

    /// Natural panel height for `state` at `width`, clamped so very long drafts scroll cleanly instead of overflowing the screen.
    static func idealHeight(for state: ReplyDraftController.State, width: CGFloat) -> CGFloat {
        switch state {
        case .idle:
            return minSize.height
        case .reading:
            return 68
        case .drafting:
            return 112
        case .message(let text):
            let textHeight = measuredHeight(text, font: .systemFont(ofSize: 13), lineSpacing: 0, width: max(120, width - 82))
            return min(max(58, ceil(textHeight) + 28), 180)
        case .ready(let draft):
            let textHeight = measuredHeight(draft, font: .systemFont(ofSize: 13.5), lineSpacing: 3, width: max(140, width - 50))
            // Header (44) + outer padding (24) + editor inner padding (22) + spacing (10) + action row (30)
            let total = ceil(textHeight) + 130
            return min(max(148, total), maxAutoHeight)
        }
    }

    private static func measuredHeight(_ text: String, font: NSFont, lineSpacing: CGFloat, width: CGFloat) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
        let rect = attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
        return rect.height
    }

    /// Above the message field when there is room, else below it; near the pointer when the field is unknown. Always inside the screen.
    static func origin(for size: CGSize, anchor: CGRect?, pointer: CGPoint = NSEvent.mouseLocation) -> CGPoint {
        let reference = anchor ?? CGRect(origin: pointer, size: .zero)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: reference.midX, y: reference.midY)) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        var x = reference.minX
        var y = reference.maxY + 8
        if y + size.height > bounds.maxY { y = reference.minY - size.height - 8 }
        x = min(max(x, bounds.minX + 8), bounds.maxX - size.width - 8)
        y = min(max(y, bounds.minY + 8), bounds.maxY - size.height - 8)
        return CGPoint(x: x, y: y)
    }
}

/// Titled with hidden chrome so macOS gives native rounded corners, drop shadow, edge resizing and background dragging.
/// `becomesKeyOnlyIfNeeded` keeps buttons non-activating while allowing clicks in the draft TextEditor to focus for inline edits.
/// The invisible titlebar container is hidden so it never intercepts clicks on header buttons.
private final class NonActivatingReplyPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel, .resizable],
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        backgroundColor = .windowBackgroundColor
        isFloatingPanel = true
        level = .floating
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = ReplyDraftPanel.minSize
        maxSize = ReplyDraftPanel.maxSize
        hideTitlebar()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        hideTitlebar()
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        hideTitlebar()
    }

    private func hideTitlebar() {
        standardWindowButton(.closeButton)?.superview?.superview?.isHidden = true
    }
}

/// Buttons and menus in a non-activating panel must respond on the very first click.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Native `NSTextView` editor for the reply draft: keeps the insertion point stable on every keystroke, responds on the first
/// click inside a non-activating panel, and uses an auto-hiding overlay scroller so short drafts never show an empty scroll track.
private struct DraftTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let textView = FirstMouseTextView()
        textView.delegate = context.coordinator
        textView.onFocusChange = { [weak coordinator = context.coordinator] focused in
            guard let coordinator, coordinator.parent.isFocused != focused else { return }
            coordinator.parent.isFocused = focused
        }
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 8, height: 9)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 2

        let attrs = Self.attributes()
        textView.font = attrs[.font] as? NSFont
        textView.textColor = .labelColor
        textView.defaultParagraphStyle = attrs[.paragraphStyle] as? NSParagraphStyle
        textView.typingAttributes = attrs
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))

        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: Self.attributes()))
        }
    }

    private static func attributes() -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [
            .font: NSFont.systemFont(ofSize: 13.5),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DraftTextEditor

        init(parent: DraftTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let updated = textView.string
            if parent.text != updated {
                parent.text = updated
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textDidEndEditing(_ notification: Notification) {
            if parent.isFocused { parent.isFocused = false }
        }
    }
}

private final class FirstMouseTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }
}
