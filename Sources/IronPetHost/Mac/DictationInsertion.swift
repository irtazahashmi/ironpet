import AppKit
import ApplicationServices
import Carbon
import IronPetCore

/// What has keyboard focus in the frontmost app when a transcript is ready.
package enum DictationFocus {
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
package protocol DictationField {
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
    /// True for a rich-text editor inside a Chromium or Electron web view, such as Discord's message box. Setting its
    /// value through Accessibility leaves the editor's own selection state stale, so arrow keys and Backspace stop
    /// working. A paste goes through the editor's input handling and keeps it consistent.
    var prefersPaste: Bool { get }
    /// What Accessibility says the field is: role, label, placeholder and the like. Nil when the app does not expose it.
    var fieldDescription: FieldDescription? { get }
}

extension DictationField {
    package var text: String? { nil }
    package var selectedText: String? { nil }
    package func replaceAll(_ text: String) -> Bool { false }
    package func selectAll() -> Bool { false }
    package var prefersPaste: Bool { false }
    package var fieldDescription: FieldDescription? { nil }
}

package protocol DictationFocusReader {
    func current() -> DictationFocus
}

/// What happened to a transcript.
package enum DictationOutcome: Equatable {
    /// Accessibility put the text at the cursor.
    case inserted
    /// The text was pasted, the app read it, and the earlier clipboard came back.
    case pasted
    /// The text was left on the clipboard because there was nowhere safe to put it.
    case copied(Reason)

    package enum Reason: Equatable {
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
package struct DictationDelivery {
    package var focus: DictationFocusReader
    package var board: NSPasteboard
    /// Sends Cmd-V to the frontmost app. False when macOS did not allow it.
    package var sendPaste: () -> Bool
    /// One wait between checks for the app to read the pasteboard.
    package var settle: () async -> Void
    /// How many times to check, so the default waits 500 ms at most before the old contents are put back.
    package var checks: Int
    /// Makes dictations that finish close together paste one at a time, so each one restores the right clipboard.
    private let queue = DeliveryQueue()

    package init(focus: DictationFocusReader, board: NSPasteboard, sendPaste: @escaping () -> Bool,
         settle: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }, checks: Int = 10) {
        self.focus = focus
        self.board = board
        self.sendPaste = sendPaste
        self.settle = settle
        self.checks = checks
    }

    /// What the text replaces.
    package enum Target: Equatable {
        /// The selection, or the caret when nothing is selected. Dictation always uses this.
        case selection
        /// Everything in the field.
        case wholeField
    }

    package func deliver(_ text: String, replacing target: Target = .selection) async -> DictationOutcome {
        await queue.enter()
        defer { queue.leave() }
        switch focus.current() {
        case .secure: return copy(text, because: .secureField)
        case .noAccess: return copy(text, because: .noAccess)
        case .none: return await paste(text, unread: .noField)
        case .field(let field):
            let web = field.prefersPaste
            let before = web ? nil : field.text
            switch target {
            case .selection:
                if !web {
                    if field.insert(text) { return .inserted }
                    // A write that changed the field but failed its own read-back has still put text in. Pasting now
                    // would write it twice.
                    if changed(field, since: before) { return .inserted }
                }
            case .wholeField:
                if !web {
                    if field.replaceAll(text) { return .inserted }
                    if changed(field, since: before) { return .inserted }
                }
                // Select everything and paste over it. If the selection did not take, the field is left as it was.
                guard field.selectAll() else { return copy(text, because: .pasteBlocked) }
            }
            return await paste(text, unread: .pasteBlocked)
        }
    }

    /// True when the field's text differs from `before`. A field whose text cannot be read counts as unchanged.
    private func changed(_ field: DictationField, since before: String?) -> Bool {
        guard let before, let after = field.text else { return false }
        return after != before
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
package struct PasteboardSnapshot {
    private let items: [[(NSPasteboard.PasteboardType, Data)]]

    package init(_ board: NSPasteboard) {
        items = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
    }

    package func restore(to board: NSPasteboard) {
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
package struct AXFocusReader: DictationFocusReader {
    package init() {}

    package func current() -> DictationFocus {
        guard AXIsProcessTrusted() else { return .noAccess }
        var value: CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        // These calls run on the main thread, so a hung app must not hold it for the 6 s default.
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .none }
        return Self.classify(value as! AXUIElement)
    }

    package static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    package static let secureSubrole = "AXSecureTextField"

    package static func classify(_ element: AXUIElement) -> DictationFocus {
        let role = string(element, kAXRoleAttribute)
        if string(element, kAXSubroleAttribute) == secureSubrole { return .secure }
        let takesText = role.map(textRoles.contains) == true || settable(element, kAXSelectedTextAttribute)
        return takesText ? .field(AXField(element: element)) : .none
    }

    package static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// The roles of the element's parents, nearest first. Stops after 40 levels or when a parent cannot be read.
    package static func ancestorRoles(of element: AXUIElement) -> [String] {
        var roles: [String] = []
        var current = element
        for _ in 0..<40 {
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            current = parent as! AXUIElement
            if let role = string(current, kAXRoleAttribute) { roles.append(role) }
        }
        return roles
    }

    package static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var flag = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &flag) == .success && flag.boolValue
    }
}

/// Tells a Chromium or Electron rich-text editor from a native field. Native WebKit views, such as the Mail compose
/// body, also sit under an AXWebArea but take Accessibility inserts correctly, so the web area alone is not enough.
package enum WebEditor {
    package static let webAreaRole = "AXWebArea"

    package static func isChromiumWebEditor(ancestorRoles: [String], frameworks: [String]) -> Bool {
        guard ancestorRoles.contains(webAreaRole) else { return false }
        return frameworks.contains { name in
            name.hasPrefix("Electron Framework") || name.hasPrefix("Chromium Embedded Framework")
                || (name.hasSuffix("Framework.framework") && ["Chrome", "Chromium", "Edge", "Brave"].contains { name.contains($0) })
        }
    }
}

package struct AXField: DictationField {
    package let element: AXUIElement

    package init(element: AXUIElement) { self.element = element }

    /// Sets the selected text, which inserts at the cursor and replaces a selection. Some apps report success and
    /// change nothing, so when the value can be read the insertion counts only if it changed.
    package func insert(_ text: String) -> Bool {
        guard AXFocusReader.settable(element, kAXSelectedTextAttribute) else { return false }
        let before = AXFocusReader.string(element, kAXValueAttribute)
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        guard let before, let after = AXFocusReader.string(element, kAXValueAttribute) else { return true }
        return after != before
    }

    package var text: String? {
        guard let value = AXFocusReader.string(element, kAXValueAttribute) else { return nil }
        if let placeholder = AXFocusReader.string(element, kAXPlaceholderValueAttribute), value == placeholder { return "" }
        return value
    }

    package var selectedText: String? { AXFocusReader.string(element, kAXSelectedTextAttribute) }

    package var fieldDescription: FieldDescription? {
        guard var role = AXFocusReader.string(element, kAXRoleAttribute) else { return nil }
        if role.hasPrefix("AX") { role = String(role.dropFirst(2)) }
        var subrole = AXFocusReader.string(element, kAXSubroleAttribute)
        if let value = subrole, value.hasPrefix("AX") { subrole = String(value.dropFirst(2)) }
        // The label element the field points to, such as the <label> of a form field.
        var labelText: String?
        var linked: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleUIElementAttribute as CFString, &linked) == .success, let linked,
           CFGetTypeID(linked) == AXUIElementGetTypeID() {
            let label = linked as! AXUIElement
            labelText = AXFocusReader.string(label, kAXTitleAttribute) ?? AXFocusReader.string(label, kAXValueAttribute)
        }
        return FieldDescription(role: role, subrole: subrole,
                                label: AXFocusReader.string(element, kAXDescriptionAttribute) ?? labelText,
                                placeholder: AXFocusReader.string(element, kAXPlaceholderValueAttribute),
                                title: AXFocusReader.string(element, kAXTitleAttribute),
                                help: AXFocusReader.string(element, kAXHelpAttribute),
                                text: text, selection: selectedText)
    }

    /// Sets the value, which replaces the text. The insertion only counts when a read back shows the new text, because some
    /// apps report success and keep their own state.
    package func replaceAll(_ text: String) -> Bool {
        guard AXFocusReader.settable(element, kAXValueAttribute),
              AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success else { return false }
        return AXFocusReader.string(element, kAXValueAttribute) == text
    }

    package var prefersPaste: Bool {
        let roles = AXFocusReader.ancestorRoles(of: element)
        guard roles.contains(WebEditor.webAreaRole) else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return false }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
        return WebEditor.isChromiumWebEditor(ancestorRoles: roles, frameworks: frameworks)
    }

    package func selectAll() -> Bool {
        guard let length = (AXFocusReader.string(element, kAXValueAttribute) as NSString?)?.length,
              AXFocusReader.settable(element, kAXSelectedTextRangeAttribute) else { return false }
        var range = CFRange(location: 0, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    package var frame: CGRect? {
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
package enum PasteKeystroke {
    package static func send() -> Bool {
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
