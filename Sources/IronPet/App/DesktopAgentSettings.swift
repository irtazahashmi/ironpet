import AppKit
import IronPetCore
import SwiftUI
import IronPetMacServer

/// Settings → Desktop agent: the shortcut, the model, speech to text and how the agent listens and answers. The switch for the
/// `desktop_*` tools and the list of recent actions stay under Screen → Desktop control.
struct DesktopAgentSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject private var voiceModels = OnDeviceVoiceModels.shared
    @ObservedObject private var keys = APIKeys.live
    @ObservedObject private var wake = WakeWordController.shared.listener

    private var control: Config.DesktopControl { store.config.desktopControl }
    private var engine: DesktopSTT.Engine { DesktopSTT.engine(for: control) }

    /// The text under the Desktop agent section.
    static let footer = "Press the shortcut, or say \"Hey\" and the companion's name if that is on, and say what to do on screen. Words right after the phrase are the first request. The agent does it in the front window. While the phrase is on the microphone stays open waiting for it, so the macOS microphone indicator is on, and the phrase is found on this Mac with the on-device speech model. The microphone stays open until the shortcut, Esc twice or the x. ironpet transcribes on this Mac as you speak, and sends each finished sentence to the agent after the end of message pause, which applies to every request. The model is an Anthropic or OpenAI key from the API key list (with none selected it uses the built-in agent's key), or the ChatGPT plan through the Codex CLI. Leave the model name blank for the default. It asks in a pill before anything that sends, deletes, pays or types a password: say yes or click Yes, and anything else cancels. It never speaks; answers and questions show beside the pet. The companion beside the pet is a flame, star or heart, and flies to where the agent clicks and types. Drag the flame, when no task runs, to give it its own resting spot. Moving the mouse or pressing a key pauses it, the shortcut resumes it, and the shortcut, Esc twice or the x on the helper stops it. It can press the Mac's own keys too: volume, brightness, media, Spotlight and Mission Control."

    private func update(_ change: @escaping (inout Config.DesktopControl) -> Void) { store.update { change(&$0.desktopControl) } }

    private var choice: DesktopSpeechChoice { control.speech ?? DesktopSpeechChoice() }

    private func setChoice(_ change: (inout DesktopSpeechChoice) -> Void) {
        var next = choice
        change(&next)
        update { $0.speech = next }
    }

    var body: some View {
        Form {
            notice
            agentSection
            Section {
                LabeledContent("What the helper did in the last hour") {
                    Button("Helper log…") { model.showHelperLog() }
                }
            } footer: {
                Text("Every request the helper heard or got from the chat, the steps it took and how each ended, including a request it handed over.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            DesktopTriggerSettings(desktop: model.desktop)
            speechSection
        }
        .formStyle(.grouped)
        .permissionStatusRefresh(model, page: .desktopAgent)
        .onAppear { voiceModels.refresh() }
    }

    // MARK: Switches the agent needs

    @ViewBuilder private var notice: some View {
        if control.enabled && !PermissionsAPI.lines(for: .desktopAgent, config: store.config, rows: model.permissionRows).isEmpty {
            Section { PermissionStatusLines(model: model, page: .desktopAgent) }
        }
        if !control.enabled || !store.config.voice.enabled {
            Section {
                if !control.enabled {
                    LabeledContent("Desktop control is off, so the agent cannot act.") {
                        Button("Turn on Desktop control") {
                            store.update { $0.desktopControl.enabled = true }
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        }
                    }
                }
                if !store.config.voice.enabled {
                    LabeledContent("Voice notes are off, so the agent cannot hear you.") {
                        Button("Turn on Voice notes") { store.update { $0.voice.enabled = true } }
                    }
                }
            }
        }
    }

    // MARK: The agent

    private var agentSection: some View {
        Section {
            ShortcutLink(title: "Desktop agent shortcut", id: "desktopAgent", model: model)
            Toggle("Start by saying \"Hey \(control.companion.displayName)\"",
                   isOn: Binding(get: { control.wakeWord }, set: { on in update { $0.wakeWord = on } }))
                .disabled(!store.config.voice.enabled)
            if control.wakeWord, let line = wake.status.summary(petName: store.config.voiceWakeName, desktopName: store.config.desktopWakeName) {
                HStack {
                    Text(line).font(.caption).foregroundStyle(wake.status.isUnavailable ? .orange : .secondary)
                    if wake.status.isUnavailable {
                        Button("Try again") { WakeWordController.shared.listener.retry() }
                    }
                }
            }
            if control.wakeWord, WakePhrase.collides(petName: store.config.voiceWakeName, desktopName: control.companion.displayName) {
                Text("\(control.companion.displayName) sounds like \(store.config.pet.name), so \"Hey \(control.companion.displayName)\" starts voice mode, not the desktop agent. Rename the pet to change that.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Picker("Model", selection: Binding(get: { control.agentProvider }, set: { provider in
                update { $0.agentProvider = provider; $0.agentModel = "" }
            })) {
                ForEach(DesktopAgentProvider.allCases) { Text($0.displayName).tag($0) }
            }
            if control.agentProvider != .chatgpt {
                APIKeyPicker(use: .desktopAgent, label: "API key")
            }
            TextField("Model name", text: Binding(get: { control.agentModel }, set: { name in update { $0.agentModel = name } }),
                      prompt: Text(control.agentProvider.modelPlaceholder))
            Picker("Companion", selection: Binding(get: { control.companion }, set: { shape in update { $0.companion = shape } })) {
                ForEach(Config.DesktopCompanion.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Element list with the screen", isOn: Binding(get: { control.elementList }, set: { on in update { $0.elementList = on } }))
            Text("Each step sends the model a list of the front window's buttons, fields and texts with the picture. Turn it off to compare how the helper does with the picture alone.")
                .font(.caption).foregroundStyle(.secondary)
            DesktopStatusLabelRow(isOn: Binding(get: { control.showStatusLabel }, set: { on in update { $0.showStatusLabel = on } }))
            DesktopSpeakRepliesRow(isOn: Binding(get: { control.speakReplies }, set: { on in update { $0.speakReplies = on } }))
            DesktopTaskTimeRow(isOn: Binding(get: { control.showTaskTime }, set: { on in update { $0.showTaskTime = on } }))
            DesktopFrameSavingRow(folder: control.saveFramesFolder) { next in update { $0.saveFramesFolder = next } }
            DesktopFlameResetRow(hasSavedSpot: control.flameHome != nil) { update { $0.flameHome = nil } }
            DesktopInterruptWordsRow(stop: control.stopWords, wait: control.waitWords) { stop, wait in
                update { $0.stopWords = stop; $0.waitWords = wait }
            }
            DesktopEffortRow(start: control.agentEffort, max: control.agentEffortMax) { start, max in
                update { $0.agentEffort = start; $0.agentEffortMax = max }
            }
            DesktopTaskLimitRow(limit: control.taskLimit) { next in update { $0.taskLimit = next } }
            DesktopEndPauseRow(seconds: control.agentEndPauseSeconds) { value in update { $0.agentEndPauseSeconds = value } }
        } header: {
            Text("Desktop agent")
        } footer: {
            Text(DesktopAgentSettings.footer)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Speech to text

    private var speechSection: some View {
        Section {
            Picker("Speech to text runs on", selection: Binding(get: { choice.provider }, set: { value in setChoice { $0.provider = value } })) {
                Text("This Mac").tag(VoiceProvider.onDevice)
                Text("A speech server").tag(VoiceProvider.server)
            }
            .pickerStyle(.segmented)
            Text(DesktopSTT.privacyNote(engine)).font(.caption).foregroundStyle(.secondary)
            switch engine {
            case .device:
                // The desktop agent always listens with Parakeet. Its download and delete are under Settings → Models.
                FixedModelRow(page: "desktop", settings: model)
                if let problem = DesktopSTT.problem(engine, parakeet: parakeetState) {
                    Text(problem).font(.caption).foregroundStyle(parakeetState == .preparing ? Color.secondary : Color.orange)
                }
            case .server:
                TextField("Server address", text: Binding(get: { choice.baseUrl }, set: { text in setChoice { $0.baseUrl = text } }),
                          prompt: Text("https://api.openai.com/v1"))
                TextField("Model", text: Binding(get: { choice.model }, set: { text in setChoice { $0.model = text } }),
                          prompt: Text("whisper-1"))
                APIKeyPicker(use: .desktopSpeech, label: "API key")
                Text("With no key picked here, it uses the Voice key.").font(.caption).foregroundStyle(.secondary)
                if let problem = DesktopSTT.problem(engine, parakeet: parakeetState, hasKeyIfRequired: true) {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Speech to text")
        } footer: {
            Text("This choice is for the desktop agent only. Voice notes, dictation and meetings keep their own setting under Voice. With a speech server, ironpet finds the end of each sentence on this Mac and sends that sentence once. Silence and background noise are never sent. A missing key, a wrong address or a failed request shows in the pill, and ironpet does not switch to another engine on its own.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var parakeetState: DesktopSTT.ParakeetState {
        if voiceModels.desktopPreparing { return .preparing }
        switch voiceModels.state(.transcription) {
        case .ready: return .ready
        case .downloading: return .downloading
        case .failed(let message): return .failed(message)
        case .notDownloaded: return .missing
        }
    }
}


/// Settings → Desktop agent: the label under the flame. Off hides it with the action texts that always showed before.
struct DesktopStatusLabelRow: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Show status under the flame", isOn: $isOn)
        Text("A few words under the flame say what the helper is doing, including the button it is about to click. Turn it off to hide them. Notices and cards show either way.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Settings → Desktop agent: whether the task card by the flame shows how long the running task has taken.
struct DesktopTaskTimeRow: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Show task time", isOn: $isOn)
        Text("Show how long the running task has taken on the task card by the flame.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Settings → Desktop agent: saves each picture the helper sends to its model, with its facts, for troubleshooting. A toggle and a folder
/// field. Turning it on with an empty field fills in `~/.ironpet/helper-frames`; the field commits on return or when it loses focus, so a
/// half-typed path is never used. Off clears the folder (empty means off); the saved files stay.
struct DesktopFrameSavingRow: View {
    static let suggestedFolder = "~/.ironpet/helper-frames"
    let folder: String
    let onChange: (String) -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(folder: String, onChange: @escaping (String) -> Void) {
        self.folder = folder
        self.onChange = onChange
        _text = State(initialValue: folder)
    }

    var body: some View {
        Toggle("Save the helper's pictures", isOn: Binding(get: { !folder.isEmpty }, set: { on in
            let next = on ? (text.isEmpty ? Self.suggestedFolder : text) : ""
            text = on ? next : text
            onChange(next)
        }))
        if !folder.isEmpty {
            TextField("Folder", text: $text, prompt: Text(Self.suggestedFolder))
                .focused($focused)
                .onSubmit { commit() }
                .onChange(of: focused) { _, now in if !now { commit() } }
        }
        Text("Saves each picture the helper sends to its model, with its facts, for troubleshooting. The pictures show your screen as the model saw it, with private windows and password fields already hidden. Turn it off when you are done.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != folder { onChange(trimmed) }
    }
}

/// Settings → Desktop agent → "Effort": the level a request starts at, and the highest level the helper may set for itself. Changing one
/// moves the other only when it must: the start never goes above the highest level (`DesktopEffortPickers`).
struct DesktopEffortRow: View {
    let start: DesktopEffortLevel
    let max: DesktopEffortLevel
    let onChange: (DesktopEffortLevel, DesktopEffortLevel) -> Void

    var body: some View {
        Picker("Effort at start", selection: Binding(get: { Swift.min(start, max) }, set: { level in
            let next = DesktopEffortPickers.choosingStart(level, max: max)
            onChange(next.start, next.max)
        })) {
            ForEach(DesktopEffortLevel.allCases) { Text($0.displayName).tag($0) }
        }
        .accessibilityIdentifier("desktop-effort-start")
        Picker("Highest effort", selection: Binding(get: { max }, set: { level in
            let next = DesktopEffortPickers.choosingMax(level, start: start)
            onChange(next.start, next.max)
        })) {
            ForEach(DesktopEffortLevel.allCases) { Text($0.displayName).tag($0) }
        }
        .accessibilityIdentifier("desktop-effort-max")
        Text("The helper can raise its effort for planning, such as a game or a target, up to the highest level, and lower it for plain clicking.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Settings → Desktop agent → "Talking to the helper": the words that stop and pause a running task, as two comma-separated fields and a
/// reset button. A field commits on return or when it loses focus, through `DesktopInterruptWords.resolve`; what it refused or moved shows
/// under the fields. An empty field turns that interrupt off.
struct DesktopInterruptWordsRow: View {
    let stop: [String]
    let wait: [String]
    let onChange: ([String], [String]) -> Void
    @State private var stopText: String
    @State private var waitText: String
    @State private var notes: [String] = []
    @FocusState private var focus: Field?
    private enum Field { case stop, wait }

    init(stop: [String], wait: [String], notes: [String] = [], onChange: @escaping ([String], [String]) -> Void) {
        self.stop = stop
        self.wait = wait
        self.onChange = onChange
        _stopText = State(initialValue: stop.joined(separator: ", "))
        _waitText = State(initialValue: wait.joined(separator: ", "))
        _notes = State(initialValue: notes)
    }

    var body: some View {
        Text("Talking to the helper").font(.headline)
        TextField("Stop words", text: $stopText, prompt: Text(DesktopInterruptWords.defaults.stop.joined(separator: ", ")))
            .focused($focus, equals: .stop)
            .onSubmit { commit() }
        TextField("Wait words", text: $waitText, prompt: Text(DesktopInterruptWords.defaults.wait.joined(separator: ", ")))
            .focused($focus, equals: .wait)
            .onSubmit { commit() }
            .onChange(of: focus) { old, now in if old != nil, now != old { commit() } }
        ForEach(notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
        Button("Reset to defaults") {
            stopText = DesktopInterruptWords.defaults.stop.joined(separator: ", ")
            waitText = DesktopInterruptWords.defaults.wait.joined(separator: ", ")
            notes = []
            onChange(DesktopInterruptWords.defaults.stop, DesktopInterruptWords.defaults.wait)
        }
        .disabled(stop == DesktopInterruptWords.defaults.stop && wait == DesktopInterruptWords.defaults.wait)
        Text("While a task runs, a sentence that starts with a stop word stops it, and one that starts with a wait word pauses it. Separate words with commas; a phrase can have up to four words. An empty list turns that interrupt off. Esc, the shortcut and the x on the helper always work.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func commit() {
        let result = DesktopInterruptWords.resolve(stopText: stopText, waitText: waitText)
        notes = result.notes
        stopText = result.lists.stop.joined(separator: ", ")
        waitText = result.lists.wait.joined(separator: ", ")
        if result.lists.stop != stop || result.lists.wait != wait { onChange(result.lists.stop, result.lists.wait) }
    }
}

/// Settings → Desktop agent: the button that sends the flame back beside the pet. It shows only while a dragged resting spot is saved,
/// and one click does it: there is no double click, because the x on the flame is easy to hit twice by accident.
struct DesktopFlameResetRow: View {
    let hasSavedSpot: Bool
    let reset: () -> Void

    var body: some View {
        if hasSavedSpot {
            Button("Reset flame position", action: reset)
            Text("You moved the flame to its own resting spot. Reset puts it back beside the pet.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Settings → Desktop agent: whether the helper's messages and the replies to requests it hands over are read aloud.
struct DesktopSpeakRepliesRow: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Speak replies", isOn: $isOn)
        Text("The helper's messages always show as text by the flame. Turn this on to also hear them, and to hear replies to requests it hands to the chat.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Settings → Desktop agent: the money limit of one task. A toggle and a dollar field. The field takes "25", "25.50" or "$7"; anything
/// else puts the last amount back. Off keeps the amount.
struct DesktopTaskLimitRow: View {
    let limit: DesktopTaskLimit
    let onChange: (DesktopTaskLimit) -> Void
    @State private var text: String

    init(limit: DesktopTaskLimit, onChange: @escaping (DesktopTaskLimit) -> Void) {
        self.limit = limit
        self.onChange = onChange
        _text = State(initialValue: String(format: "%.2f", limit.dollars))
    }

    private func commit() {
        var next = limit
        next.dollars = DesktopTaskLimit.accept(text, previous: limit.dollars)
        text = String(format: "%.2f", next.dollars)
        if next != limit { onChange(next) }
    }

    var body: some View {
        Toggle("Money limit per task", isOn: Binding(get: { limit.enabled }, set: { on in
            var next = limit
            next.enabled = on
            onChange(next)
        }))
        HStack {
            Text("Stop a task at")
            Text("$")
            TextField("Dollars", text: $text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
                .disabled(!limit.enabled)
                .accessibilityLabel("Money limit per task in dollars")
                .onSubmit(commit)
        }
        .foregroundStyle(limit.enabled ? .primary : .secondary)
        Text("A task stops when its estimated cost reaches this amount. You get a notice at every dollar before that. The cost is an estimate from the price list.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// The end of message pause: how long a sentence has to stay quiet before it goes to the agent. It applies to every request.
struct DesktopEndPauseRow: View {
    var seconds: Double
    var onChange: (Double) -> Void

    var body: some View {
        Stepper(value: Binding(get: { seconds }, set: onChange), in: Config.DesktopControl.agentEndPauseRange, step: 0.1) {
            Text("End of message pause: \(seconds, specifier: "%.1f") s")
        }
        .accessibilityIdentifier("desktop-end-pause")
    }
}
