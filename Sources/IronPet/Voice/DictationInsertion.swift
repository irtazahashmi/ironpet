import AppKit
import ApplicationServices
import Carbon

/// What has keyboard focus in the frontmost app when a transcript is ready.
enum DictationFocus {
    /// A text field that takes text.
    case field(DictationField)
    /// A password field. It never gets text.
    case secure
    /// Nothing that takes text has focus.
    case none
    /// ironpet is not allowed to read other apps' fields.
    case noAccess
}

/// A focused text field in another app.
protocol DictationField {
    /// Puts `text` at the cursor through Accessibility. False when the app did not take it.
    func insert(_ text: String) -> Bool
    /// The field's frame in screen coordinates with a bottom-left origin. The recording bar no longer follows it.
    var frame: CGRect? { get }
    /// The whole text of the field, nil when the app does not expose it. A placeholder is not text.
    var text: String? { get }
    /// The selected text, empty when only a caret is set, nil when the app does not expose it.
    var selectedText: String? { get }
    /// Replaces the whole text of the field through Accessibility. False when the app did not take it.
    func replaceAll(_ text: String) -> Bool
    /// Selects the whole text, so a paste replaces all of it. False when the app did not take it.
    func selectAll() -> Bool
}

extension DictationField {
    var text: String? { nil }
    var selectedText: String? { nil }
    func replaceAll(_ text: String) -> Bool { false }
    func selectAll() -> Bool { false }
}

protocol DictationFocusReader {
    func current() -> DictationFocus
}

/// What happened to a transcript.
enum DictationOutcome: Equatable {
    /// Accessibility put the text at the cursor.
    case inserted
    /// The text was pasted, the app read it, and the earlier clipboard came back.
    case pasted
    /// The text was left on the clipboard because there was nowhere safe to put it.
    case copied(Reason)

    enum Reason: Equatable {
        case secureField
        /// No text field has focus, or the app did not read the clipboard after a paste into it.
        case noField
        case noAccess
        /// The paste keystroke could not be sent, or the app did not read the clipboard after it.
        case pasteBlocked
    }
}

/// Puts a transcript at the cursor: Accessibility first, then a paste that gives the clipboard back. The paste does not
/// need an Accessibility text field, because some apps (terminals, custom-drawn views) take a paste without one. It
/// never targets a secure field. When the app does not read the clipboard after the paste, the text stays on the
/// clipboard so nothing is lost.
@MainActor
struct DictationDelivery {
    var focus: DictationFocusReader
    var board: NSPasteboard
    /// Sends Cmd-V to the frontmost app. False when macOS did not allow it.
    var sendPaste: () -> Bool
    /// One wait between checks for the app to read the pasteboard.
    var settle: () async -> Void
    /// How many times to check, so the default waits 500 ms at most before the old contents are put back.
    var checks: Int
    /// Makes dictations that finish close together paste one at a time, so each one restores the right clipboard.
    private let queue = DeliveryQueue()

    init(focus: DictationFocusReader, board: NSPasteboard, sendPaste: @escaping () -> Bool,
         settle: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }, checks: Int = 10) {
        self.focus = focus
        self.board = board
        self.sendPaste = sendPaste
        self.settle = settle
        self.checks = checks
    }

    /// What the text replaces.
    enum Target: Equatable {
        /// The selection, or the caret when nothing is selected. Dictation always uses this.
        case selection
        /// Everything in the field.
        case wholeField
    }

    func deliver(_ text: String, replacing target: Target = .selection) async -> DictationOutcome {
        await queue.enter()
        defer { queue.leave() }
        switch focus.current() {
        case .secure: return copy(text, because: .secureField)
        case .noAccess: return copy(text, because: .noAccess)
        case .none: return await paste(text, unread: .noField)
        case .field(let field):
            switch target {
            case .selection:
                if field.insert(text) { return .inserted }
            case .wholeField:
                if field.replaceAll(text) { return .inserted }
                // Select everything and paste over it. If the selection did not take, the field is left as it was.
                guard field.selectAll() else { return copy(text, because: .pasteBlocked) }
            }
            return await paste(text, unread: .pasteBlocked)
        }
    }

    private func copy(_ text: String, because reason: DictationOutcome.Reason) -> DictationOutcome {
        board.clearContents()
        board.setString(text, forType: .string)
        return .copied(reason)
    }

    /// Offers the text on the clipboard without writing it, pastes, and waits for the app to read it. A read restores
    /// the earlier contents unless something else wrote to the clipboard in the meantime. No read leaves the text on
    /// the clipboard.
    private func paste(_ text: String, unread: DictationOutcome.Reason) async -> DictationOutcome {
        let saved = PasteboardSnapshot(board)
        let provider = LazyText(text)
        board.clearContents()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        board.writeObjects([item])
        let ours = board.changeCount
        guard sendPaste() else { return copy(text, because: .pasteBlocked) }
        for _ in 0..<checks {
            if provider.wasRead { break }
            await settle()
        }
        guard provider.wasRead else {
            // Writing plain text replaces the lazy item, so the text no longer depends on `provider`.
            if board.changeCount == ours { return copy(text, because: unread) }
            return .copied(unread)
        }
        if board.changeCount == ours { saved.restore(to: board) }
        return .pasted
    }
}

/// Serves the transcript only when an app reads the clipboard, which is how a paste is known to have landed.
private final class LazyText: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private(set) var wasRead = false

    init(_ text: String) { self.text = text }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        wasRead = true
        item.setString(text, forType: type)
    }
}

/// Lets one delivery run at a time. Waiters resume in the order they arrived.
@MainActor
private final class DeliveryQueue {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

/// Everything on a pasteboard, so it can be put back byte for byte.
struct PasteboardSnapshot {
    private let items: [[(NSPasteboard.PasteboardType, Data)]]

    init(_ board: NSPasteboard) {
        items = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
    }

    func restore(to board: NSPasteboard) {
        board.clearContents()
        let restored = items.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { board.writeObjects(restored) }
    }
}

// MARK: - Accessibility

/// Reads the focused element of the frontmost app.
struct AXFocusReader: DictationFocusReader {
    func current() -> DictationFocus {
        guard AXIsProcessTrusted() else { return .noAccess }
        var value: CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        // These calls run on the main thread, so a hung app must not hold it for the 6 s default.
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .none }
        return Self.classify(value as! AXUIElement)
    }

    static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    static let secureSubrole = "AXSecureTextField"

    static func classify(_ element: AXUIElement) -> DictationFocus {
        let role = string(element, kAXRoleAttribute)
        if string(element, kAXSubroleAttribute) == secureSubrole { return .secure }
        let takesText = role.map(textRoles.contains) == true || settable(element, kAXSelectedTextAttribute)
        return takesText ? .field(AXField(element: element)) : .none
    }

    fileprivate static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    fileprivate static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var flag = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &flag) == .success && flag.boolValue
    }
}

struct AXField: DictationField {
    let element: AXUIElement

    /// Sets the selected text, which inserts at the cursor and replaces a selection. Some apps report success and
    /// change nothing, so when the value can be read the insertion counts only if it changed.
    func insert(_ text: String) -> Bool {
        guard AXFocusReader.settable(element, kAXSelectedTextAttribute) else { return false }
        let before = AXFocusReader.string(element, kAXValueAttribute)
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        guard let before, let after = AXFocusReader.string(element, kAXValueAttribute) else { return true }
        return after != before
    }

    var text: String? {
        guard let value = AXFocusReader.string(element, kAXValueAttribute) else { return nil }
        if let placeholder = AXFocusReader.string(element, kAXPlaceholderValueAttribute), value == placeholder { return "" }
        return value
    }

    var selectedText: String? { AXFocusReader.string(element, kAXSelectedTextAttribute) }

    /// Sets the value, which replaces the text. The insertion only counts when a read back shows the new text, because some
    /// apps report success and keep their own state.
    func replaceAll(_ text: String) -> Bool {
        guard AXFocusReader.settable(element, kAXValueAttribute),
              AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success else { return false }
        return AXFocusReader.string(element, kAXValueAttribute) == text
    }

    func selectAll() -> Bool {
        guard let length = (AXFocusReader.string(element, kAXValueAttribute) as NSString?)?.length,
              AXFocusReader.settable(element, kAXSelectedTextRangeAttribute) else { return false }
        var range = CFRange(location: 0, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    var frame: CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent),
              let primary = NSScreen.screens.first else { return nil }
        // Accessibility measures from the top left of the primary screen, AppKit from the bottom left.
        return CGRect(x: origin.x, y: primary.frame.height - origin.y - extent.height, width: extent.width, height: extent.height)
    }
}

/// Posts Cmd-V to the frontmost app.
enum PasteKeystroke {
    static func send() -> Bool {
        guard AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }
}
