import AppKit
import SwiftUI

/// The draft, with Insert, Edit and Discard. The panel never becomes the key window, so the buttons work by click only; the keyboard
/// shortcuts on them apply if the panel is ever made key.
struct ReplyDraftView: View {
    @ObservedObject var controller: ReplyDraftController

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch controller.state {
            case .idle:
                EmptyView()
            case .reading, .drafting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.state == .reading ? "Reading the conversation…" : "Writing a reply…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { controller.discard() }.keyboardShortcut(.cancelAction)
                }
            case .message(let text):
                HStack(alignment: .top, spacing: 8) {
                    Text(text).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Close") { controller.discard() }.keyboardShortcut(.cancelAction)
                }
            case .ready(let draft):
                ScrollView {
                    Text(draft)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                HStack {
                    Button("Discard") { controller.discard() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Edit") { controller.edit() }
                    Button("Insert") { controller.insert() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(12)
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply draft")
    }
}

/// A floating panel that never takes focus from the app the user is replying in, so Insert reaches that app's field. It never
/// becomes key; a click reaches its buttons without activating ironpet.
@MainActor
final class ReplyDraftPanel {
    private let controller: ReplyDraftController
    private var panel: NSPanel?

    init(controller: ReplyDraftController) {
        self.controller = controller
        controller.onVisibility = { [weak self] visible in visible ? self?.show() : self?.hide() }
    }

    private func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if let host = panel.contentView as? NSHostingView<ReplyDraftView> {
            let size = host.fittingSize
            panel.setContentSize(size)
            panel.setFrameOrigin(Self.origin(for: size, anchor: controller.anchorFrame))
        }
        panel.orderFrontRegardless()
    }

    private func hide() { panel?.orderOut(nil) }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: ReplyDraftView(controller: controller))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        return panel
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
