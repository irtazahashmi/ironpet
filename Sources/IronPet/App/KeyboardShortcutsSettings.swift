import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// Settings → Keyboard shortcuts: every IronPet shortcut, grouped by where it works, with its keys, a reset and a conflict check.
struct KeyboardShortcutsSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @State private var confirmingReset = false

    private static let footers: [ShortcutScope: String] = [
        .anywhere: "These work in every app. Another app or macOS may already use some keys; a key that is taken shows a warning.",
        .listening: "Held only while ironpet is recording, so other apps keep these keys the rest of the time.",
        .app: "These work in any ironpet window and in the menu bar.",
        .mainWindow: "These work in the main window.",
        .chat: "These work in the chat.",
        .memory: "These work in Memory.",
        .dashboard: "These work on a dashboard.",
        .editors: "These work in the editors for notes, pages and messages.",
    ]

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                ForEach(ShortcutScope.allCases, id: \.self) { scope in
                    Section {
                        ForEach(KeyboardShortcuts.rows.filter { $0.scope == scope }) { row in
                            ShortcutRow(id: row.id, model: model).id(row.id)
                        }
                    } header: {
                        Text(scope.title)
                    } footer: {
                        Text(Self.footers[scope] ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("Reset all shortcuts…", role: .destructive) { confirmingReset = true }
                        .disabled(store.config.shortcuts.isEmpty && store.config.hotkeys == Config.Hotkeys())
                        .accessibilityIdentifier("shortcut.resetAll")
                } footer: {
                    Text("Every shortcut goes back to the keys it had when you installed ironpet.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .onAppear { scrollToFocus(proxy) }
            .onChange(of: model.focusShortcut) { _, _ in scrollToFocus(proxy) }
        }
        .confirmationDialog("Reset every shortcut?", isPresented: $confirmingReset) {
            Button("Reset all", role: .destructive) { store.update { KeyboardShortcuts.resetAll(in: &$0) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every shortcut returns to its default keys, including the ones you turned off.")
        }
    }

    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard let focus = model.focusShortcut else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .center) }
            model.focusShortcut = nil
        }
    }
}

/// One row of the Keyboard shortcuts page: a button that records new keys, Off, Reset, and the messages for a refusal or a warning.
struct ShortcutRow: View {
    let id: String
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @State private var recording = false
    @State private var monitor: Any?
    @State private var message: String?

    private var spec: ShortcutSpec? { KeyboardShortcuts.row(id) }
    private var value: String { KeyboardShortcuts.value(for: id, in: store.config) }
    private var isFn: Bool { id == "dictation" && value.lowercased() == FnDictationTrigger.configValue }
    private var isChanged: Bool { !KeyboardShortcuts.isDefault(id, in: store.config) }

    /// The value on file that no key press could have written: hand-edited text that does not parse.
    private var unreadable: Bool {
        guard let spec, !value.isEmpty, !isFn else { return false }
        switch spec.kind {
        case .combo: return KeyCombo(value) == nil
        case .modifierSet: return KeyboardShortcuts.modifiers(value) == nil
        case .readOnly: return false
        }
    }

    var body: some View {
        if let spec {
            LabeledContent {
                if case .readOnly(let reason) = spec.kind {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(spec.defaultValue).foregroundStyle(.secondary)
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    controls(spec)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(spec.title)
                    Text(spec.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let feature = spec.requires {
                        Text("Works while \(feature) is on").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("shortcut.\(id)")
            .onDisappear(perform: stopRecording)
        }
    }

    private func controls(_ spec: ShortcutSpec) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack {
                Button(action: toggleRecording) {
                    Text(recording ? "Type shortcut…" : KeyboardShortcuts.display(spec, value: value)).frame(minWidth: 110)
                }
                .accessibilityIdentifier("shortcut.\(id).record")
                if recording {
                    Button("Cancel", action: stopRecording)
                } else {
                    if id == "dictation", !isFn {
                        Button("Use Fn") { store.update { KeyboardShortcuts.set(id, FnDictationTrigger.configValue, in: &$0) } }
                            .help("Hold Fn to talk, release to type. Needs Input Monitoring.")
                    }
                    if isChanged {
                        Button("Reset") { store.update { KeyboardShortcuts.reset(id, in: &$0) }; message = nil }
                            .help("Back to \(KeyboardShortcuts.display(spec, value: spec.defaultValue))")
                            .accessibilityIdentifier("shortcut.\(id).reset")
                    }
                    if !value.isEmpty {
                        Button { store.update { KeyboardShortcuts.set(id, "", in: &$0) } } label: { Image(systemName: SharedSymbols.removeAttachment) }
                            .buttonStyle(.borderless)
                            .help("Turn this shortcut off")
                    }
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange)
            } else if model.failedHotKeys.contains(value), spec.scope == .anywhere {
                Text("In use by another app; pick another.").font(.caption).foregroundStyle(.orange)
            } else if unreadable {
                Text("Can't read \"\(value)\" in config.json.").font(.caption).foregroundStyle(.orange)
            } else if let warning = KeyboardShortcuts.systemShortcutWarning(for: id, value: value) {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func toggleRecording() { recording ? stopRecording() : startRecording() }

    private func startRecording() {
        guard let spec else { return }
        message = nil
        recording = true
        // Every IronPet shortcut pauses, not only the global ones, so a key pressed here never runs its old action.
        model.actions.suspendHotKeys(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event, spec)
            return nil
        }
    }

    private func handle(_ event: NSEvent, _ spec: ShortcutSpec) {
        guard let key = Shortcut.keyName(forCode: Int(event.keyCode)) else {
            message = "That key isn't supported as a shortcut."
            return
        }
        let modifiers = KeyCombo.Modifiers(event.modifierFlags)
        // Esc only cancels where it cannot be a shortcut. Where bare keys are allowed it is a key like any other, and Cancel stops.
        if key == "escape", modifiers.isEmpty, spec.scope == .anywhere {
            stopRecording()
            return
        }
        let text: String
        if spec.kind == .modifierSet {
            guard let digit = Int(key), (1...9).contains(digit) else {
                message = "Press a digit from 1 to 9 with the keys you want."
                return
            }
            guard !modifiers.isDisjoint(with: [.command, .option, .control]) else {
                message = "Use ⌘, ⌥ or ⌃ (Shift alone isn't enough)."
                return
            }
            text = modifiers.labels.joined(separator: "+")
        } else {
            let combo = KeyCombo(modifiers: modifiers, key: key)
            if let reason = combo.rejection(in: spec.scope) {
                message = reason
                return
            }
            text = combo.text
        }
        if let conflict = KeyboardShortcuts.conflictMessage(for: id, value: text, in: store.config) {
            message = conflict
            return
        }
        store.update { KeyboardShortcuts.set(id, text, in: &$0) }
        stopRecording()
    }

    private func stopRecording() {
        guard recording else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        model.actions.suspendHotKeys(false)
    }
}

/// A read-only line in another Settings page: the current keys of a shortcut and a button to the Keyboard shortcuts page.
struct ShortcutLink: View {
    let title: String
    let id: String
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        LabeledContent(title) {
            HStack {
                Text(KeyboardShortcuts.display(for: id, in: store.config)).foregroundStyle(.secondary)
                Button("Change in Keyboard shortcuts") {
                    model.focusShortcut = id
                    model.tab = "shortcuts"
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("shortcutLink.\(id)")
            }
        }
    }
}
