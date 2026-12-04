import AppKit
import IronPetCore
import SwiftUI

/// A window that edits the tone prompt of one reply kind in full, so it is easy to read and change. It saves to the same prompt as
/// Settings → Prompts, through `PromptsAPI`, so Reset to default and the default text behave the same in both places.
@MainActor
final class ReplyTonePromptWindow {
    private var window: NSWindow?
    private let model: ReplyTonePromptModel

    init(prompts: @escaping () -> PromptsAPI?) {
        model = ReplyTonePromptModel(prompts: prompts)
    }

    func show(_ kind: ReplyKind) {
        model.open(kind)
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ReplyTonePromptView(model: model)))
            window.title = "Reply tone"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 520, height: 420))
            window.minSize = NSSize(width: 420, height: 300)
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class ReplyTonePromptModel: ObservableObject {
    private let prompts: () -> PromptsAPI?
    @Published private(set) var kind: ReplyKind = .standard
    @Published private(set) var saved: PromptsAPI.Prompt?
    @Published var draft = ""
    @Published var message: String?

    init(prompts: @escaping () -> PromptsAPI?) {
        self.prompts = prompts
    }

    var hasUnsavedEdit: Bool { draft != (saved?.text ?? "") }
    var isDefault: Bool { saved.map { $0.text == $0.defaultText } ?? true }

    func open(_ kind: ReplyKind) {
        self.kind = kind
        message = nil
        load()
    }

    func load() {
        guard let api = prompts(), let prompt = try? api.get(kind.promptId) else {
            saved = nil
            draft = ""
            message = "Prompts are not available yet."
            return
        }
        saved = prompt
        draft = prompt.text
    }

    func save() {
        guard let api = prompts() else { return }
        do {
            saved = try api.save(kind.promptId, text: draft)
            draft = saved?.text ?? draft
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func reset() {
        guard let api = prompts() else { return }
        do {
            saved = try api.reset(kind.promptId)
            draft = saved?.text ?? ""
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

struct ReplyTonePromptView: View {
    @ObservedObject var model: ReplyTonePromptModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(model.kind.label) tone").font(.title3.weight(.semibold))
                Text("How the reply draft is written when this tone is chosen in the reply panel. Write it as instructions, in the words you want the agent to follow. Changes apply to the next draft.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $model.draft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("\(model.kind.label) tone text")
            HStack(spacing: 12) {
                if let message = model.message {
                    Text(message).font(.caption).foregroundStyle(.orange)
                } else {
                    Text(model.isDefault ? "Default text" : "Edited").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Button("Reset to default") { model.reset() }
                    .disabled(model.isDefault && !model.hasUnsavedEdit)
                Button("Save") { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasUnsavedEdit)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { model.load() }
    }
}
