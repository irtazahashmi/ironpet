import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// One action the picker can run.
struct PickerCommand: Identifiable {
    let action: PickerAction
    let symbol: String
    let run: @MainActor () -> Void
    var id: String { action.id }
}

/// What the picker's actions call outside the window. `AppDelegate` fills them in; the defaults do nothing.
struct PickerAppActions {
    var newChat: () -> Void = {}
    var voiceNote: () -> Void = {}
    var spokenMessage: () -> Void = {}
    var dictation: () -> Void = {}
    var askAboutWindow: () -> Void = {}
    var askAboutRegion: () -> Void = {}
    var meeting: () -> Void = {}
    var desktopAgent: () -> Void = {}
    var fillField: () -> Void = {}
    var openSettings: (_ tab: String?) -> Void = { _ in }
    var copyVersion: () -> Void = {}
    var checkForUpdates: () -> Void = {}
    var about: () -> Void = {}
}

/// The list of actions the picker offers: where to go, what to start, and the Settings pages. The ids are stable, because the recents
/// list keeps them.
@MainActor
enum ActionPickerCommands {
    static func make(rows: [SidebarRow], config: Config, window: IronPetWindowModel, app: PickerAppActions,
                     chatOpen: Bool, find: @escaping () -> Void, textSize: @escaping (_ id: String) -> Void) -> [PickerCommand] {
        var commands: [PickerCommand] = []
        func add(_ id: String, _ title: String, _ symbol: String, keys: String? = nil, words: [String] = [], run: @escaping @MainActor () -> Void) {
            let shown = keys.flatMap { KeyboardShortcuts.display(for: $0, in: config) }.flatMap { $0 == "Off" ? nil : $0 }
            commands.append(PickerCommand(action: PickerAction(id: id, title: title, keywords: words, shortcut: shown), symbol: symbol, run: run))
        }
        let modifiers = KeyboardShortcuts.sidebarModifiers(in: config)
        for row in rows {
            let keys = row.section == .dashboard ? nil : row.section.shortcutLabel(in: rows.compactMap { $0.dashboardID == nil ? $0.section : nil },
                                                                                 modifiers: modifiers)
            let id = row.dashboardID.map { "go.dashboard.\($0)" } ?? "go.\(row.section.rawValue)"
            commands.append(PickerCommand(action: PickerAction(id: id, title: "Go to \(row.title)", keywords: ["open", "show"], shortcut: keys),
                                          symbol: row.symbol, run: { row.dashboardID.map { window.open(dashboard: $0) } ?? { window.section = row.section }() }))
        }
        add("newChat", "New chat", SharedSymbols.chat, keys: "app.newChat", words: ["conversation"]) { app.newChat() }
        add("toggleSidebar", "Show or hide the sidebar", "sidebar.left", keys: "window.toggleSidebar", words: ["collapse", "expand"]) { window.toggleSidebar() }
        if chatOpen { add("find", "Find in chat", "magnifyingglass", keys: "chat.find", words: ["search"]) { find() } }
        if config.voice.enabled {
            add("voiceNote", "Voice note", SharedSymbols.microphone, keys: "voice", words: ["voice", "record", "speak"]) { app.voiceNote() }
            add("spokenMessage", "Spoken message", "waveform", keys: "voiceMode", words: ["voice", "talk", "speak"]) { app.spokenMessage() }
            add("dictation", "Dictation", "text.cursor", keys: "dictation", words: ["voice", "type", "speak"]) { app.dictation() }
        }
        add("askWindow", "Ask about front window", SharedSymbols.screen, keys: "captureWindow", words: ["screenshot", "capture"]) { app.askAboutWindow() }
        add("askRegion", "Ask about a region", "viewfinder", keys: "captureRegion", words: ["screenshot", "capture", "select"]) { app.askAboutRegion() }
        if config.meetings.enabled { add("meeting", "Start or stop a meeting", SharedSymbols.meetings, keys: "meeting", words: ["transcript", "record"]) { app.meeting() } }
        if config.desktopControl.enabled, config.voice.enabled {
            add("desktopAgent", "Desktop agent", "cursorarrow.motionlines", keys: "desktopAgent", words: ["voice", "control", "computer"]) { app.desktopAgent() }
        }
        add("fillField", "Fill this field", "square.and.pencil", keys: "replyDraft", words: ["reply", "draft"]) { app.fillField() }
        add("textBigger", "Make text bigger", "textformat.size.larger", keys: "app.textBigger", words: ["zoom", "font"]) { textSize("bigger") }
        add("textSmaller", "Make text smaller", "textformat.size.smaller", keys: "app.textSmaller", words: ["zoom", "font"]) { textSize("smaller") }
        add("textActual", "Actual size", "textformat.size", keys: "app.textActualSize", words: ["zoom", "font", "reset"]) { textSize("actual") }
        add("settings", "Open Settings", SharedSymbols.settings, keys: "app.settings", words: ["preferences"]) { app.openSettings(nil) }
        for page in SettingsView.pages {
            add("settings.\(page.tag)", "Settings: \(page.title)", page.symbol, words: page.tag == "voice" ? ["voice"] : []) { app.openSettings(page.tag) }
        }
        add("copyVersion", "Copy version", "doc.on.doc", keys: "copyVersion") { app.copyVersion() }
        add("checkForUpdates", "Check for updates", "arrow.triangle.2.circlepath") { app.checkForUpdates() }
        add("about", "About IronPet", "info.circle") { app.about() }
        return commands
    }
}

/// The picker's state: the query, the ranked list and the selected row.
@MainActor
final class ActionPickerModel: ObservableObject {
    static let recentsKey = "actionPickerRecents"
    /// Rows visible at once; more scroll.
    static let visibleRows = 10

    let commands: [PickerCommand]
    private let defaults: UserDefaults
    private let dismiss: () -> Void

    @Published var query = "" { didSet { if query != oldValue { selection = 0 } } }
    @Published var selection = 0

    init(commands: [PickerCommand], defaults: UserDefaults = .standard, dismiss: @escaping () -> Void) {
        self.commands = commands
        self.defaults = defaults
        self.dismiss = dismiss
    }

    var recents: [String] { defaults.stringArray(forKey: Self.recentsKey) ?? [] }

    /// The commands for the query, best match first.
    var results: [PickerCommand] {
        let ranked = ActionPickerRanking.rank(commands.map(\.action), query: query, recents: recents).map(\.id)
        let byID = Dictionary(commands.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ranked.compactMap { byID[$0] }
    }

    func move(_ delta: Int) {
        let count = results.count
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
    }

    /// Runs the selected row, or the one at `index`, and closes the picker.
    func run(at index: Int? = nil) {
        let list = results
        let position = index ?? selection
        guard list.indices.contains(position) else { return }
        let command = list[position]
        defaults.set(ActionPickerRanking.recording(command.id, in: recents), forKey: Self.recentsKey)
        dismiss()
        command.run()
    }

    func cancel() { dismiss() }
}

/// The action picker: a search field and the matching actions, centred near the top of the main window.
struct ActionPickerView: View {
    @ObservedObject var model: ActionPickerModel
    @FocusState private var focused: Bool
    @Environment(\.textScale) private var scale

    private static let rowHeight: CGFloat = 30

    var body: some View {
        ZStack(alignment: .top) {
            // A click outside closes the picker without running anything.
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { model.cancel() }
            card
                .padding(.top, 60)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Action picker")
    }

    private var card: some View {
        let results = model.results
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Type an action", text: $model.query)
                    .textFieldStyle(.plain)
                    .scaledFont(15)
                    .focused($focused)
                    .onSubmit { model.run() }
                    .onKeyPress(.upArrow) { model.move(-1); return .handled }
                    .onKeyPress(.downArrow) { model.move(1); return .handled }
                    .onKeyPress(.escape) { model.cancel(); return .handled }
                    .accessibilityIdentifier("actionPicker.query")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            if results.isEmpty {
                Text("No matching action")
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight * 1.5)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, command in
                                row(command, selected: index == model.selection)
                                    .id(command.id)
                                    .onTapGesture { model.run(at: index) }
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: min(CGFloat(results.count), CGFloat(ActionPickerModel.visibleRows)) * Self.rowHeight * scale + 8)
                    .onChange(of: model.selection) { _, selection in
                        if results.indices.contains(selection) { proxy.scrollTo(results[selection].id) }
                    }
                }
            }
        }
        .frame(width: 480)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12)))
                .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        }
        .onAppear { focused = true }
    }

    private func row(_ command: PickerCommand, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: command.symbol)
                .frame(width: 18)
                .foregroundStyle(selected ? Color.white : Color.secondary)
            Text(command.action.title)
                .scaledFont(13.5)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let shortcut = command.action.shortcut {
                Text(shortcut)
                    .scaledFont(12)
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
            }
        }
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight * scale)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("actionPicker.row.\(command.id)")
    }
}
