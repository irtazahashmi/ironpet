import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// "Previous chats" in the chat settings popover: this Mac's threads and those synced from other devices (sync step 4c). The chat each
/// device has open carries that device's symbol and name on the right (mockup 01b). An `NSMenu`, since a SwiftUI menu on macOS draws
/// no right-aligned text. Delete lists only this Mac's own chats: only the device that owns a session deletes it (decision 8).
struct HistoryMenuButton: View {
    let history: [ChatThreadInfo]
    let open: (ChatThreadInfo) -> Void
    let delete: (ChatThreadInfo) -> Void
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button {
            HistoryMenu.make(history, open: open, delete: delete).popUp(below: anchor.view)
        } label: {
            Label("Previous chats", systemImage: SharedSymbols.history)
        }
        .background(MenuAnchorView(anchor: anchor))
        .pointerCursor()
        .accessibilityIdentifier("previous-chats")
    }
}

/// The view a menu pops up under. A class, so the representable sets it once and the button reads it later.
final class MenuAnchor {
    weak var view: NSView?
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}

@MainActor
enum HistoryMenu {
    /// The text of a row, as before sync step 4: an automation's run, a voice conversation, or the title and its folder.
    static func title(_ thread: ChatThreadInfo) -> String {
        if thread.isAutomationRun { return "\(thread.automationName ?? thread.title) — automation run" }
        // A phone's session has no folder.
        if thread.voice == true || thread.workspace.isEmpty { return thread.title }
        return "\(thread.title) — \(URL(fileURLWithPath: thread.workspace).lastPathComponent)"
    }

    static func symbol(_ thread: ChatThreadInfo) -> String? {
        if thread.isAutomationRun { return "gearshape.2" }
        if thread.voice == true { return SharedSymbols.microphoneActive }
        return nil
    }

    static func make(_ history: [ChatThreadInfo], open: @escaping (ChatThreadInfo) -> Void,
                     delete: @escaping (ChatThreadInfo) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard !history.isEmpty else {
            let empty = NSMenuItem(title: "No previous chats", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return menu
        }
        let font = NSFont.menuFont(ofSize: 0)
        // One right tab for every row, past the widest title, so each device label ends at the menu's right edge.
        let widest = history.map { (title($0) as NSString).size(withAttributes: [.font: font]).width + (symbol($0) == nil ? 0 : 22) }.max() ?? 0
        let labels = history.compactMap(\.device).map { ($0.name as NSString).size(withAttributes: [.font: font]).width + 20 }.max() ?? 0
        let tab = ceil(widest + labels + 40)
        for thread in history {
            let item = ActionMenuItem(title(thread)) { open(thread) }
            if let symbol = symbol(thread) { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            if let device = thread.device { item.attributedTitle = row(title(thread), device: device, tab: tab, font: font) }
            menu.addItem(item)
        }
        let own = history.filter(\.isLocal)
        guard !own.isEmpty else { return menu }
        menu.addItem(.separator())
        let deleting = NSMenuItem(title: "Delete a chat", action: nil, keyEquivalent: "")
        deleting.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        let submenu = NSMenu()
        for thread in own {
            submenu.addItem(ActionMenuItem(title(thread)) { if confirmDelete(thread) { delete(thread) } })
        }
        deleting.submenu = submenu
        menu.addItem(deleting)
        return menu
    }

    /// The title, then the device's symbol and name in the secondary color at the right edge.
    static func row(_ title: String, device: ChatDeviceLabel, tab: CGFloat, font: NSFont) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: tab)]
        let text = NSMutableAttributedString(string: title + "\t", attributes: [.font: font, .paragraphStyle: style])
        let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        if let symbol = NSImage(systemSymbolName: device.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular).applying(.init(hierarchicalColor: .secondaryLabelColor))) {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = CGRect(x: 0, y: font.descender + 1, width: symbol.size.width, height: symbol.size.height)
            text.append(NSAttributedString(attachment: attachment))
            text.append(NSAttributedString(string: " ", attributes: secondary))
        }
        text.append(NSAttributedString(string: device.name, attributes: secondary))
        return text
    }

    /// Deleting a chat removes it on every device, so it asks first.
    static func confirmDelete(_ thread: ChatThreadInfo) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Delete \"\(thread.title)\"?"
        alert.informativeText = "The chat is deleted on this Mac and on every device it syncs with."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// A menu item that runs a closure.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

extension NSMenu {
    /// Opens the menu with its top-left corner under `view`, as a pop-up button does.
    func popUp(below view: NSView?) {
        guard let view else { return }
        let point = NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 4 : -4)
        popUp(positioning: nil, at: point, in: view)
    }
}
