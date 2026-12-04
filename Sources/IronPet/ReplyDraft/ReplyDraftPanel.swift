import AppKit
import Combine
import IronPetCore
import SwiftUI

/// The draft, with the tone, Insert, Edit and Discard. The panel never becomes the key window, so the buttons work by click only;
/// the keyboard shortcuts on them apply if the panel is ever made key.
struct ReplyDraftView: View {
    @ObservedObject var controller: ReplyDraftController
    /// Opens the window that edits the tone prompt of the kind.
    var editTone: (ReplyKind) -> Void = { _ in }

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch controller.state {
            case .idle:
                EmptyView()
            case .reading:
                status(title: "Reading the conversation…", detail: "Only the window in front is read.")
            case .drafting:
                status(title: "Writing a reply…", detail: "Nothing is sent. The draft appears here to review.")
                toneRow
            case .message(let text):
                message(text)
            case .ready(let draft):
                toneRow
                draftCard(draft)
                actions
            }
        }
        .padding(14)
        .frame(width: Self.width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply draft")
    }

    /// The step that is running, with Cancel on the right. The detail says what happens to the text.
    private func status(title: String, detail: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Cancel") { controller.discard() }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
    }

    /// The tone the draft is written in: a dropdown, and a pencil that opens the tone's prompt in its own window. Choosing a tone
    /// writes the draft again in that tone.
    private var toneRow: some View {
        HStack(spacing: 6) {
            Text("Tone")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Tone", selection: Binding(get: { controller.kind }, set: { controller.choose($0) })) {
                ForEach(ReplyKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            Button { editTone(controller.kind) } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Edit the \(controller.kind.label) tone")
            .accessibilityLabel("Edit the \(controller.kind.label) tone")
            Spacer(minLength: 0)
        }
    }

    /// The draft in full and selectable, on its own card so it reads as the text that will be inserted.
    private func draftCard(_ draft: String) -> some View {
        Text(draft)
            .font(.body)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Discard on the left; Edit and Insert on the right. Insert is the default and the prominent button.
    private var actions: some View {
        HStack(spacing: 8) {
            Button("Discard") { controller.discard() }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
            Spacer(minLength: 8)
            Button("Edit") { controller.edit() }
            Button("Insert") { controller.insert() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func message(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Close") { controller.discard() }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
    }
}

/// A floating panel that never takes focus from the app the user is replying in, so Insert reaches that app's field. It never
/// becomes key; a click reaches its buttons without activating ironpet. The user can drag it anywhere by its background, and it
/// stays where they put it while the draft changes.
@MainActor
final class ReplyDraftPanel {
    private let controller: ReplyDraftController
    private let toneWindow: ReplyTonePromptWindow
    private var panel: NSPanel?
    private var stateChanges: AnyCancellable?

    init(controller: ReplyDraftController, toneWindow: ReplyTonePromptWindow) {
        self.controller = controller
        self.toneWindow = toneWindow
        controller.onVisibility = { [weak self] visible in visible ? self?.show() : self?.hide() }
        // The panel is sized to what it shows, but the draft arrives later and is taller than the working row. Measure again on each
        // change, or the panel stays the height of the row and the draft is cut off.
        stateChanges = controller.$state
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fit() }
    }

    /// A new press: the panel goes back to the message field, as a fresh draft does.
    private func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if let host = panel.contentView as? NSHostingView<ReplyDraftView> {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            panel.setContentSize(size)
            panel.setFrameOrigin(Self.origin(for: size, anchor: controller.anchorFrame))
        }
        panel.orderFrontRegardless()
    }

    /// A state change inside the same press: the panel takes the new height and keeps its top edge where the user left it.
    private func fit() {
        guard controller.state != .idle, let panel, let host = panel.contentView as? NSHostingView<ReplyDraftView> else { return }
        let topLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        host.layoutSubtreeIfNeeded()
        panel.setContentSize(host.fittingSize)
        panel.setFrameTopLeftPoint(topLeft)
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
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let window = toneWindow
        let host = NSHostingView(rootView: ReplyDraftView(controller: controller, editTone: { window.show($0) }))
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
