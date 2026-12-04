import AppKit
import Combine
import IronPetCore
import SwiftUI

/// The draft, with Insert, Edit and Discard. The panel never becomes the key window, so the buttons work by click only; the keyboard
/// shortcuts on them apply if the panel is ever made key.
struct ReplyDraftView: View {
    @ObservedObject var controller: ReplyDraftController
    /// Opens the window that edits the tone prompt of the kind.
    var editTone: (ReplyKind) -> Void = { _ in }

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch controller.state {
            case .idle:
                EmptyView()
            case .reading:
                working(reading: true)
            case .drafting:
                working(reading: false)
                tonePicker
            case .message(let text):
                HStack(alignment: .top, spacing: 8) {
                    Text(text).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Close") { controller.discard() }.keyboardShortcut(.cancelAction)
                }
            case .ready(let draft):
                ready(draft)
            }
        }
        .padding(12)
        .frame(width: Self.width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply draft")
    }

    /// The row shown while the window is read and the agent writes. Its title says which step is running and the caption says what
    /// happens to the text, so the wait reads as progress and not as a stuck panel.
    private func working(reading: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(reading ? "Reading the conversation…" : "Writing a reply…")
                    .font(.headline)
                Text(reading ? "Only the window in front is read." : "Nothing is sent. The draft appears here to review.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Cancel") { controller.discard() }.keyboardShortcut(.cancelAction)
        }
    }

    /// Picks the tone the draft is written in, from a dropdown. Choosing one writes the draft again in that tone. The pencil opens
    /// the tone's prompt in its own window.
    private var tonePicker: some View {
        HStack(spacing: 8) {
            Text("Tone").font(.callout).foregroundStyle(.secondary)
            Picker("Tone", selection: Binding(get: { controller.kind }, set: { controller.choose($0) })) {
                ForEach(ReplyKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            Button { editTone(controller.kind) } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help("Edit the \(controller.kind.label) tone")
                .accessibilityLabel("Edit the \(controller.kind.label) tone")
        }
    }

    /// The finished draft, in full and selectable, above the three actions. Insert is the default and the prominent button.
    private func ready(_ draft: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            tonePicker
            Text(draft)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Discard") { controller.discard() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Edit") { controller.edit() }
                Button("Insert") { controller.insert() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// A floating panel that never takes focus from the app the user is replying in, so Insert reaches that app's field. It never
/// becomes key; a click reaches its buttons without activating ironpet.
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
        // The panel is sized when it appears, but the draft arrives later and is taller than the working row. Measure again on every
        // change, or the panel stays the height of the row and the draft is cut off.
        stateChanges = controller.$state
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fit() }
    }

    private func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        fit()
        panel.orderFrontRegardless()
    }

    /// Sizes the panel to what the view needs now and places it again, since the size and the room it needs change with the state.
    private func fit() {
        guard controller.state != .idle, let panel, let host = panel.contentView as? NSHostingView<ReplyDraftView> else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        panel.setFrameOrigin(Self.origin(for: size, anchor: controller.anchorFrame))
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
