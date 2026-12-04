import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// A compact, resizable window that edits the tone prompts for reply drafts. It saves to the same prompts as Settings → Prompts,
/// through `PromptsAPI`, so Reset to default and the default text behave the same in both places.
@MainActor
final class ReplyTonePromptWindow {
    static let defaultSize = NSSize(width: 440, height: 300)
    static let minSize = NSSize(width: 340, height: 220)
    static let maxSize = NSSize(width: 820, height: 680)

    private var window: NSWindow?
    private let model: ReplyTonePromptModel

    init(prompts: @escaping () -> PromptsAPI?) {
        model = ReplyTonePromptModel(prompts: prompts)
    }

    func show(_ kind: ReplyKind) {
        model.open(kind)
        if window == nil {
            let host = NSHostingController(rootView: ReplyTonePromptView(model: model, onClose: { [weak self] in
                self?.window?.close()
            }))
            // Without `sizingOptions = []`, SwiftUI's expanding TextEditor grows the window to fill the screen.
            host.sizingOptions = []
            let window = NSWindow(contentViewController: host)
            window.title = "Reply Tone"
            window.styleMask = [.titled, .closable, .resizable]
            window.level = .floating
            window.setContentSize(Self.defaultSize)
            window.minSize = Self.minSize
            window.maxSize = Self.maxSize
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        // Triggered from a non-activating panel while another app is frontmost: cooperative activation can be ignored on macOS 14+,
        // so activate explicitly and bring the editor straight to the front.
        if !NSApp.isActive { NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps]) }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

@MainActor
final class ReplyTonePromptModel: ObservableObject {
    private let prompts: () -> PromptsAPI?
    @Published var kind: ReplyKind = .standard
    @Published private(set) var savedText = ""
    @Published private(set) var defaultText = ""
    @Published var draft = ""
    @Published var message: String?
    @Published var justSaved = false

    init(prompts: @escaping () -> PromptsAPI?) {
        self.prompts = prompts
    }

    /// `--render-previews` only: populates sample text without touching `~/.ironpet/prompts`.
    func loadPreview(kind: ReplyKind, text: String, edited: Bool = false) {
        self.kind = kind
        savedText = text
        defaultText = edited ? "Original default text." : text
        draft = text
        message = nil
        justSaved = false
    }

    var hasUnsavedEdit: Bool { draft != savedText }
    var isDefault: Bool { savedText == defaultText }

    func open(_ kind: ReplyKind) {
        self.kind = kind
        message = nil
        justSaved = false
        load()
    }

    func select(_ newKind: ReplyKind) {
        guard newKind != kind else { return }
        open(newKind)
    }

    func load() {
        guard let api = prompts(), let prompt = try? api.get(kind.promptId) else {
            savedText = ""
            defaultText = ""
            draft = ""
            message = "Prompts are not available yet."
            return
        }
        savedText = prompt.text
        defaultText = prompt.defaultText
        draft = prompt.text
    }

    func save() {
        guard let api = prompts() else { return }
        do {
            let prompt = try api.save(kind.promptId, text: draft)
            savedText = prompt.text
            defaultText = prompt.defaultText
            draft = prompt.text
            message = nil
            justSaved = true
        } catch {
            message = error.localizedDescription
            justSaved = false
        }
    }

    func reset() {
        guard let api = prompts() else { return }
        do {
            let prompt = try api.reset(kind.promptId)
            savedText = prompt.text
            defaultText = prompt.defaultText
            draft = prompt.text
            message = nil
            justSaved = false
        } catch {
            message = error.localizedDescription
        }
    }
}

struct ReplyTonePromptView: View {
    @ObservedObject var model: ReplyTonePromptModel
    var onClose: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Tone")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Menu {
                        ForEach(ReplyKind.allCases, id: \.self) { kind in
                            Button { model.select(kind) } label: {
                                if model.kind == kind {
                                    Label(kind.label, systemImage: SharedSymbols.allow)
                                } else {
                                    Text(kind.label)
                                }
                            }
                        }
                    } label: {
                        Label(model.kind.label, systemImage: ReplyDraftView.toneSymbol(model.kind))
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
                    .accessibilityLabel("Tone: \(model.kind.label)")

                    Spacer(minLength: 8)
                    statusBadge
                }

                Text("Instructions for replies written in the \(model.kind.label.lowercased()) tone. Changes apply to the next draft.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextEditor(text: $model.draft)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .accessibilityLabel("\(model.kind.label) tone instructions")
                    .onChange(of: model.draft) { _, _ in
                        if model.justSaved && model.hasUnsavedEdit { model.justSaved = false }
                    }

                if let message = model.message {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            HStack(spacing: 8) {
                Button("Reset to Default") { model.reset() }
                    .disabled(model.isDefault && !model.hasUnsavedEdit)
                Spacer(minLength: 8)
                Button("Close") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasUnsavedEdit)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var statusBadge: some View {
        if model.justSaved {
            Text("Saved")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.14), in: Capsule())
        } else if !model.isDefault || model.hasUnsavedEdit {
            Text(model.hasUnsavedEdit ? "Unsaved" : "Edited")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.14), in: Capsule())
        }
    }
}
