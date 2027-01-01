import AppKit
import ImageIO
import IronPetCore
import IronPetKit
import SwiftUI
import UniformTypeIdentifiers
import IronPetMacServer

/// `--render-previews <dir> [--sprite <sheet.png>] [--background <id>] [--pet-name <name>]`: renders the main UI with made-up sample data to PNGs, plus an
/// animated `pet.gif` of Ghost reacting to an agent, for checking the design without clicking through it and for the
/// README (`scripts/screenshots.sh`).
/// Nothing here reads your sessions, alerts or chats.
@MainActor
enum PreviewRenderer {
    /// Sizes on disk for the voice previews, close to the real downloads (Kokoro was measured at 111.7 MB, Supertonic-3 at 174.7 MB).
    nonisolated static func sampleBytes(_ kind: OnDeviceVoiceModels.Kind) -> Int64 {
        switch kind {
        case .transcription: 482_000_000
        case .speech: 111_669_248
        case .whisper: 653_000_000
        case .whisperLargeV3: 648_000_000
        case .supertonic: 174_743_552
        }
    }

    /// The Inbox as a task list, from sample data: the list By date and By source, the short add form, the details panel (also in the
    /// narrowest window), and an item ticked with the pointer over another row. Each state draws its own sample list, because ticking
    /// writes to it. `--only inbox` renders just these.
    static func renderInboxTaskList(to dir: URL) {
        let groupingSuite = UserDefaults(suiteName: "ironpet-previews-grouping") ?? .standard
        defer {
            groupingSuite.removePersistentDomain(forName: "ironpet-previews-grouping")
            InboxView.groupingDefaults = .standard
            InboxView.preview = nil
        }
        InboxView.groupingDefaults = groupingSuite
        let needsYou = NeedsYouAPI(sample: [
            NeedsYouEntry(id: "terminal:t17y", kind: .terminal(address: "t17y"), title: "web-app", detail: "Waiting for a permission"),
            NeedsYouEntry(id: "pr:acme/api#17", kind: .pullRequestToReview, title: "Add rate limiting to public endpoints", detail: "Review requested, api-server #17",
                          url: URL(string: "https://github.com/acme/api/pull/17")),
        ])
        let sessions = SessionStore()
        sessions.loadPreview(sampleSessions)
        let signals = SignalStore()
        let chat = ChatSession(restore: false)
        func window(_ width: CGFloat) -> some View {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.section = .inbox
            return IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: sampleTasks(), chat: Self.chatModel(chat),
                                     needsYou: needsYou, actions: .none)
                .frame(width: width, height: 780).panel()
        }
        let states: [(String, InboxGroupingMode, InboxView.Preview, CGFloat)] = [
            ("inbox-task-list", .date, InboxView.Preview(), 780),
            ("inbox-task-list-by-source", .source, InboxView.Preview(), 780),
            ("inbox-add", .date, InboxView.Preview(adding: true), 780),
            ("inbox-add-typed", .date, InboxView.Preview(adding: true, addTitle: "Book a room for the team day"), 780),
            ("inbox-details", .date, InboxView.Preview(opened: "Reply to Sam about the Q4 budget"), 780),
            ("inbox-details-narrow", .date, InboxView.Preview(opened: "Reply to Sam about the Q4 budget"), 720),
            ("inbox-done", .date, InboxView.Preview(hovered: "Decide whether to install the new build", ticked: ["Reply to Sam about the Q4 budget"]), 780),
        ]
        for (name, mode, state, width) in states {
            InboxView.preview = state
            InboxGroupingStore(defaults: groupingSuite, key: InboxGroupingStore.macKey).mode = mode
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(window(width), to: dir, name + suffix, scheme: scheme)
            }
        }
    }

    static func run(arguments: [String]) {
        guard let index = arguments.firstIndex(of: "--render-previews"), arguments.count > index + 1 else { return }
        let dir = URL(fileURLWithPath: arguments[index + 1])
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sprite = arguments.firstIndex(of: "--sprite").flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }
        // Default settings, whatever is in your config.json. The pet is called Ghost unless `--pet-name` gives another name.
        var config = Config()
        config.pet.sprite = sprite
        if let name = arguments.firstIndex(of: "--pet-name").flatMap({ arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }) {
            config.pet.name = name
        }
        if let id = arguments.firstIndex(of: "--background").flatMap({ arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }) {
            config.chat.background = id
        }
        ConfigStore.shared.usePreview(config)
        let atlas = Atlas.loadDefault(sprite: sprite)
        let name = config.pet.name

        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "desktop-avatar" {
            renderDesktopAvatar(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1,
           arguments[onlyIndex + 1] == "reply-draft" {
            renderReplyDraft(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "chat-widgets" {
            renderChatWidgets(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1,
           arguments[onlyIndex + 1] == "tool-steps" {
            renderToolStepRows(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "inbox" {
            renderInboxTaskList(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "connections" {
            renderConnections(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "speakers" {
            var on = config
            on.meetings.recogniseSpeakers = true
            ConfigStore.shared.usePreview(on)
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(Form { SpeakerSettings(meetings: nil) }.formStyle(.grouped).frame(width: 560, height: 360).panel(), to: dir, "settings-speakers" + suffix, scheme: scheme)
                render(Form { SpeakerSettings(meetings: nil, previewLocked: true) }.formStyle(.grouped).frame(width: 560, height: 360).panel(), to: dir, "settings-speakers-locked" + suffix, scheme: scheme)
                render(Form { SpeakerSettings(meetings: nil, previewUnreadable: 3) }.formStyle(.grouped).frame(width: 560, height: 360).panel(), to: dir, "settings-speakers-unreadable" + suffix, scheme: scheme)
            }
            return
        }
        // The notes of a meeting: in the recording bubble, empty and typed, and on the meeting's page.
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "meeting-notes" {
            renderMeetingNotes(to: dir)
            renderMeetingBubble(to: dir)
            return
        }
        // The one flame at a target with the end card beside it, near the right edge, and at rest by the pet at its first show (S344).
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "one-flame" {
            renderOneFlame(to: dir)
            return
        }
        // The label under the flame at rest and by the pointer, and the Show status row, light and dark.
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "status-label" {
            renderStatusLabel(to: dir)
            renderStatusLabelAtRest(to: dir)
            renderStatusLabelPlacement(to: dir)
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                for (name, on) in [("on", true), ("off", false)] {
                    render(Form { Section { DesktopStatusLabelRow(isOn: .constant(on)) } }.formStyle(.grouped).frame(width: 560, height: 130).panel(), to: dir,
                           "settings-status-label-\(name)" + suffix, scheme: scheme)
                    render(Form { Section { DesktopTaskTimeRow(isOn: .constant(on)) } }.formStyle(.grouped).frame(width: 560, height: 130).panel(), to: dir,
                           "settings-task-time-\(name)" + suffix, scheme: scheme)
                    render(Form { Section { DesktopFrameSavingRow(folder: on ? "/Users/Shared/pr1092-frames" : "") { _ in } } }.formStyle(.grouped).frame(width: 560, height: 190).panel(), to: dir,
                           "settings-save-frames-\(name)" + suffix, scheme: scheme)
                    render(Form { Section { DesktopFlameResetRow(hasSavedSpot: on, reset: {}) } }.formStyle(.grouped).frame(width: 560, height: 130).panel(), to: dir,
                           "settings-flame-reset-\(on ? "saved" : "none")" + suffix, scheme: scheme)
                    render(Form { Section { DesktopInterruptWordsRow(stop: on ? DesktopInterruptWords.defaults.stop : DesktopInterruptWords.defaults.stop + ["enough"],
                                                                   wait: DesktopInterruptWords.defaults.wait,
                                                                   notes: on ? [] : ["\u{2018}pause\u{2019} is in both lists; it counts as a stop word."]) { _, _ in } } }
                        .formStyle(.grouped).frame(width: 560, height: 330).panel(), to: dir,
                           "settings-interrupt-words-\(on ? "defaults" : "note")" + suffix, scheme: scheme)
                    render(Form { Section { DesktopSpeakRepliesRow(isOn: .constant(on)) } }.formStyle(.grouped).frame(width: 560, height: 130).panel(), to: dir,
                           "settings-speak-replies-\(name)" + suffix, scheme: scheme)
                }
            }
            return
        }
        // The end of message pause row and the footer of Settings → Desktop agent, which no longer has the old listening-mode toggle.
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "desktop-end-pause" {
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(Form {
                    Section {
                        DesktopEndPauseRow(seconds: Config.DesktopControl.defaultAgentEndPauseSeconds) { _ in }
                    } header: {
                        Text("Desktop agent")
                    } footer: {
                        Text(DesktopAgentSettings.footer).font(.caption).foregroundStyle(.secondary)
                    }
                }.formStyle(.grouped).frame(width: 560, height: 330).panel(), to: dir, "settings-desktop-end-pause" + suffix, scheme: scheme)
            }
        }
        // The Money limit per task row of Settings → Desktop agent, on and off.
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "task-limit" {
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                for (name, limit) in [("on", DesktopTaskLimit()), ("off", DesktopTaskLimit(enabled: false, dollars: 25))] {
                    render(Form { Section { DesktopTaskLimitRow(limit: limit) { _ in } } }.formStyle(.grouped).frame(width: 560, height: 190).panel(), to: dir,
                           "settings-task-limit-\(name)" + suffix, scheme: scheme)
                }
            }
        }
        // The Keep recordings row of the meeting settings, at its default (30 days) with no change log behind it.
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "keep-recordings" {
            let meetings = MeetingsAPI(recorder: MeetingController(), library: MeetingLibrary(root: sampleMeetings()))
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(Form { KeepRecordingsSection(meetings: meetings) }.formStyle(.grouped).frame(width: 560, height: 170).panel(), to: dir,
                       "settings-keep-recordings" + suffix, scheme: scheme)
            }
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "desktop-triggers" {
            renderDesktopTriggers(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "dashboard-widgets" {
            renderDashboardWidgets(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "dashboard-back" {
            renderDashboardBack(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "dashboard-edit" {
            renderDashboardEdit(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "dashboard-tooltips" {
            renderDashboardTooltips(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "dashboard-examples" {
            renderDashboardExamples(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "review" {
            renderWeeklyReview(to: dir, config: config)
            return
        }

        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "composer" {
            renderComposerCapsule(to: dir)
            return
        }

        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "sessions" {
            renderSessionDevices(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "claude-agent" {
            renderClaudeAgent(to: dir)
            renderOnboarding(to: dir)
            return
        }
        if let onlyIndex = arguments.firstIndex(of: "--only"), arguments.count > onlyIndex + 1, arguments[onlyIndex + 1] == "chatgpt-signin" {
            renderChatGPTSignIn(to: dir)
            return
        }

        let spriteB = arguments.firstIndex(of: "--sprite-b").flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }
        renderSeveralAgents(to: dir, spriteA: sprite, spriteB: spriteB)
        renderSessionDevices(to: dir)
        renderReplyDraft(to: dir)
        renderToolStepRows(to: dir)
        renderChatWidgets(to: dir)
        renderWeeklyReview(to: dir, config: config)
        for (file, preview) in [("chat", ChatSession.Preview.done), ("chat-approval", .approval), ("chat-markdown", .markdown), ("chat-form", .form), ("chat-rows", .rows)] {
            let session = ChatSession(restore: false)
            session.loadPreview(preview)
            render(ChatView(session: Self.chatModel(session)).frame(width: 520, height: 640).panel(), to: dir, file)
        }
        renderBackgroundWork(to: dir)
        renderOnboarding(to: dir)
        // The composer while a voice note records.
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            let session = ChatSession(restore: false)
            session.loadPreview(.done)
            let model = Self.chatModel(session)
            model.voice.loadPreview()
            render(ChatView(session: model).frame(width: 520, height: 640).panel(), to: dir, "chat-voice-recording" + suffix, scheme: scheme)
        }
        // The composer and the dictation bar before the microphone has delivered sound.
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            let session = ChatSession(restore: false)
            session.loadPreview(.done)
            let model = Self.chatModel(session)
            model.voice.loadOpeningPreview()
            render(ChatView(session: model).frame(width: 520, height: 640).panel(), to: dir, "chat-voice-opening" + suffix, scheme: scheme)
            let voice = VoiceController()
            voice.loadOpeningPreview()
            let backdrop = scheme == .dark ? Color(white: 0.07) : Color(white: 0.93)
            render(DictationPill(voice: voice, accent: .pink).padding(24).background(backdrop), to: dir, "dictation-bar-opening" + (suffix.isEmpty ? "-dark" : "-light"), scheme: scheme)
        }
        renderComposerCapsule(to: dir)
        // The dictation bar over another app, in two accent colours and both appearances.
        for (accent, color) in [("pink", Color.pink), ("blue", Color.blue), ("green", Color.green)] {
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                let voice = VoiceController()
                voice.loadPreview()
                let backdrop = scheme == .dark ? Color(white: 0.07) : Color(white: 0.93)
                render(DictationPill(voice: voice, accent: color).padding(24).background(backdrop), to: dir, "dictation-bar-\(accent)-\(suffix)", scheme: scheme)
            }
        }
        // The reply markdown sample at the narrow chat width and a wider one, in both appearances, and with find open.
        for width in [420.0, 520.0] {
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                for (label, find) in [("", ChatFind.RowHighlight?.none), ("-find", ChatFind.RowHighlight(query: "item", current: ChatFind.Match(item: UUID(), segment: 3, occurrence: 0)))] {
                    let view = MarkdownView(text: ChatSession.sampleMarkdown, find: find)
                        .font(.system(size: 13.5))
                        .padding(16)
                        .frame(width: width, alignment: .leading)
                        .background(Color(nsColor: .windowBackgroundColor))
                    render(view, to: dir, "markdown-\(Int(width))\(label)-\(suffix)", scheme: scheme)
                }
            }
        }
        // Selection from another app waiting in the composer as context.
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            let session = ChatSession(restore: false)
            session.loadPreview(.done)
            let model = Self.chatModel(session)
            model.attachedSelection = FrontSelection(
                text: "Can we ship the selection chip this week?\nLooks good on my side.",
                appName: "Slack", windowTitle: "ana (DM)")
            model.input = "summarize this"
            render(ChatView(session: model).frame(width: 520, height: 640).panel(), to: dir, "chat-selection-context" + suffix, scheme: scheme)
        }
        // A request the desktop agent handed over: the chip names the window without text.
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            let session = ChatSession(restore: false)
            session.loadPreview(.done)
            session.items.append(ChatSession.Item(kind: .user("check my email"), origin: ChatSession.voiceOrigin,
                                                  selection: FrontSelection.handover(text: nil, appName: "Mail", windowTitle: "Inbox", note: nil),
                                                  handover: ChatHandover(reason: "needs an answer", note: nil)))
            render(ChatView(session: Self.chatModel(session)).frame(width: 520, height: 640).panel(), to: dir, "chat-handover-chip" + suffix, scheme: scheme)
        }
        // A ~60 KB crash log pasted into the chat: over the paste limits, so the input shows an attachment chip.
        let pasted = ChatSession(restore: false)
        pasted.loadPreview(.done)
        let log = (0..<1_800).map { "0x\(String($0, radix: 16)) frame \($0) in IronPet.crash()" }.joined(separator: "\n")
        let pasteDir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pasteDir) }
        let pastedModel = Self.chatModel(pasted)
        pastedModel.attach(PasteIntake.importPaste(pasteboardHolding(log), imageDirectory: pasteDir, textDirectory: pasteDir))
        render(ChatView(session: pastedModel).frame(width: 520, height: 640).panel(), to: dir, "chat-pasted-text")
        let settings = ChatSession(restore: false)
        settings.loadPreview(.done)
        settings.receiveModes(current: "bypassPermissions", modes: [
            AgentMode(id: "default", name: "Default"), AgentMode(id: "acceptEdits", name: "Accept Edits"), AgentMode(id: "plan", name: "Plan Mode"),
            AgentMode(id: "auto", name: "Auto"), AgentMode(id: "bypassPermissions", name: "Bypass Permissions")])
        settings.receiveModels([ChatModel(id: "opus", name: "Opus"), ChatModel(id: "sonnet", name: "Sonnet"), ChatModel(id: "haiku", name: "Haiku")])
        settings.model = "opus"
        settings.voiceModel = "haiku"
        render(ChatView(session: Self.chatModel(settings), settingsOnly: true).panel(), to: dir, "chat-settings")
        // An agent that lists no models cannot switch between turns, so its voice model row is disabled with a reason.
        let noModels = ChatSession(restore: false)
        noModels.loadPreview(.done)
        noModels.receiveModels([])
        render(ChatView(session: Self.chatModel(noModels), settingsOnly: true).panel(), to: dir, "chat-settings-no-voice-model")
        // A spoken message answered by the voice model says which model it was.
        let voiced = ChatSession(restore: false)
        voiced.loadPreview(.done)
        voiced.receiveModels([ChatModel(id: "opus", name: "Opus"), ChatModel(id: "haiku", name: "Haiku")])
        if let index = voiced.items.lastIndex(where: { if case .user = $0.kind { return true } else { return false } }) {
            voiced.items[index].answeredBy = "Haiku"
        }
        render(ChatView(session: Self.chatModel(voiced)).frame(width: 520, height: 640).panel(), to: dir, "chat-voice-model")
        renderBuiltinAgent(to: dir)
        renderClaudeAgent(to: dir)

        let sessions = SessionStore()
        sessions.loadPreview(sampleSessions)
        let signals = SignalStore()
        sampleSignals.forEach { signals.add($0, notify: false) }
        let tasks = sampleTasks()
        let chat = ChatSession(restore: false)
        chat.loadPreview(.done)
        let meetingLibrary = MeetingLibrary(root: sampleMeetings())
        // Each meeting shows the device that recorded it (sync step 7): the newest came from the iPhone, the other was recorded here.
        meetingLibrary.deviceLabels = { _ in
            ["2026-11-16-0930": ChatDeviceLabel(name: "iPhone", symbol: SharedSymbols.sourceIPhone),
             "2026-11-13-1400": ChatDeviceLabel(name: "MacBook Pro", symbol: SharedSymbols.sourceMac)]
        }
        meetingLibrary.loadNow()
        let meetings = MeetingsAPI(recorder: MeetingController(), library: meetingLibrary)
        func list(_ sessions: SessionStore, tasks: TasksAPI, on section: IronPetSection? = nil, height: CGFloat = 560, needsYou: NeedsYouAPI? = nil) -> some View {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.section = section ?? IronPetSection.needingAttention(agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks)
            return IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(chat),
                                     meetings: meetings, needsYou: needsYou, actions: .none)
                .frame(width: 780, height: height).panel()
        }
        render(list(sessions, tasks: tasks, on: .chat), to: dir, "window-chat")
        render(list(sessions, tasks: tasks, on: .chat), to: dir, "window-chat-light", scheme: .light)
        render(list(sessions, tasks: tasks, on: .transcripts), to: dir, "transcripts")
        // The same section mid-run: the row and the header show the stage, and Regenerate is disabled for the other meeting.
        meetingLibrary.regenerator.loadPreview(active: "2026-11-16-0930", .transcribing(chunk: 2, of: 5))
        render(list(sessions, tasks: tasks, on: .transcripts), to: dir, "transcripts-regenerating")
        meetingLibrary.regenerator.clearPreview()
        render(list(sessions, tasks: tasks), to: dir, "agents")
        // The window opens on Alerts when no agent needs you or is working.
        render(list(SessionStore(), tasks: tasks), to: dir, "alerts")
        render(list(sessions, tasks: tasks, on: .actions), to: dir, "actions")
        // Notifications, from made-up entries: one unread and open with its description and links, one read, one without links.
        let notificationStore = NotificationStore(database: Database.open(path: nil, migrations: NotificationStore.migrations).database)
        let releaseEntry = notificationStore.add(NotificationDraft(source: "release-notes", type: .backgroundResult, title: "Release notes",
                                                    description: "Drafted the notes for **v2.4**.\n\n- 3 fixes\n- 1 new setting\n\nOne item needs a decision before it ships.",
                                                    links: [NotificationLink(.url, "https://example.com/releases/2.4", label: "Draft on the wiki"),
                                                            NotificationLink(.thread, "preview-thread", label: "Run in chat history")]))
        let readEntry = notificationStore.add(NotificationDraft(source: "water", type: .reminder, title: "Time for water", description: "Drink a glass of water."))
        _ = notificationStore.add(NotificationDraft(source: NotificationItem.systemSource, type: .approval, title: "Ghost wants to: run swift test",
                                                    description: "swift test --filter DemoTests"))
        if let readEntry { notificationStore.markRead(readEntry.id) }
        let notificationsModel = NotificationsModel(api: NotificationsAPI(store: notificationStore))
        notificationsModel.select(releaseEntry?.id ?? "")
        // The list loads in the background: let the main run loop take it in before the views are drawn.
        let loadDeadline = Date().addingTimeInterval(5)
        while (!notificationsModel.isLoaded || notificationsModel.items.isEmpty) && Date() < loadDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        func notificationsWindow(scheme: ColorScheme) -> some View {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.section = .notifications
            return IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, notifications: notificationsModel, chat: Self.chatModel(chat),
                                     meetings: meetings, actions: .none)
                .frame(width: 780, height: 560).panel()
        }
        render(notificationsWindow(scheme: .dark), to: dir, "notifications")
        render(notificationsWindow(scheme: .light), to: dir, "notifications-light", scheme: .light)
        // The Screen section: recent captures and the search field, with capture on and off, then a search.
        let capturesStore = CaptureStore(database: Database.open(path: nil, migrations: CaptureStore.migrations).database)
        let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack"), browser = CaptureApp(bundleId: "com.apple.Safari", name: "Safari")
        for (app, title, url, lines, ago) in [
            (slack, "ana (DM) - Acme", nil as String?, ["Ana", "Can you review PR 4649 before lunch?", "The deploy waits for it."], 600.0),
            (browser, "Add screen capture by Ana", "https://github.com/acme/app/pull/4649",
             ["Add screen capture", "Ana wants to merge 3 commits into main", "Checks: 12 passed"], 300.0),
            (slack, "ana (DM) - Acme", nil, ["Ana", "Can you review PR 4649 before lunch?", "The deploy waits for it.", "Looks good, merging now."], 60.0),
        ] {
            _ = try? capturesStore.ingest(app: app, title: title, url: url, trigger: .typingPause, lines: lines, now: Date().addingTimeInterval(-ago))
        }
        let screenStatus = CaptureStatusModel()
        screenStatus.captureCount = capturesStore.captureCount
        screenStatus.lastCapture = Date().addingTimeInterval(-60)
        let screenConfig = ConfigStore.shared.config
        var captureOn = screenConfig
        captureOn.screenCapture.enabled = true
        ConfigStore.shared.usePreview(captureOn)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(ScreenSection(model: screenStatus, screen: ScreenAPI(service: CaptureService(store: capturesStore, config: { ConfigStore.shared.config.screenCapture }))).frame(width: 900, height: 560).panel(), to: dir, "screen-captures" + suffix, scheme: scheme)
        }
        var captureOff = screenConfig
        captureOff.screenCapture.enabled = false
        ConfigStore.shared.usePreview(captureOff)
        render(ScreenSection(model: CaptureStatusModel()).frame(width: 600, height: 460).panel(), to: dir, "screen-off")
        ConfigStore.shared.usePreview(screenConfig)
        render(list(sessions, tasks: tasks, on: .inbox), to: dir, "inbox")
        render(list(sessions, tasks: tasks, on: .inbox), to: dir, "inbox-light", scheme: .light)
        // The three groupings. The choice lives in a throwaway suite, so the preview never changes the user's own.
        let groupingSuite = UserDefaults(suiteName: "ironpet-previews-grouping") ?? .standard
        InboxView.groupingDefaults = groupingSuite
        for mode in InboxGroupingMode.allCases {
            InboxGroupingStore(defaults: groupingSuite, key: InboxGroupingStore.macKey).mode = mode
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(list(sessions, tasks: tasks, on: .inbox, height: 780), to: dir, "inbox-group-\(mode.rawValue)" + suffix, scheme: scheme)
            }
        }
        groupingSuite.removePersistentDomain(forName: "ironpet-previews-grouping")
        InboxView.groupingDefaults = .standard
        renderInboxTaskList(to: dir)
        let noTasks = TasksAPI(store: TaskStore(database: Database.open(path: nil, migrations: TaskStore.migrations).database))
        render(list(sessions, tasks: noTasks, on: .inbox), to: dir, "inbox-empty")
        // The live Needs you list: a Herdr terminal, an agent at a prompt and two pull requests.
        let needsYou = NeedsYouAPI(sample: [
            NeedsYouEntry(id: "terminal:t17y", kind: .terminal(address: "t17y"), title: "#780 inbox logic / feat/780-needs-you-list", detail: "claude-code in ironpet"),
            NeedsYouEntry(id: "session:claude:7", kind: .agentPrompt(sessionID: "claude:7"), title: "billing-service", detail: "Claude Code, Allow rm -rf build/?"),
            NeedsYouEntry(id: "pr:acme/app#412", kind: .pullRequestToMerge, title: "Cache the sprite sheets", detail: "acme/app#412, Green, ready to merge",
                          url: URL(string: "https://github.com/acme/app/pull/412")),
            NeedsYouEntry(id: "pr:acme/api#97", kind: .pullRequestToReview, title: "Retry failed webhooks", detail: "acme/api#97, Asks for your review",
                          url: URL(string: "https://github.com/acme/api/pull/97")),
        ])
        render(list(sessions, tasks: tasks, on: .inbox, needsYou: needsYou), to: dir, "inbox-needs-you")
        render(list(sessions, tasks: tasks, on: .inbox, needsYou: needsYou), to: dir, "inbox-needs-you-light", scheme: .light)
        render(list(sessions, tasks: noTasks, on: .inbox, needsYou: needsYou), to: dir, "inbox-needs-you-empty")

        // The brief and recap bubbles are built from the same sample stores plus a meeting on the last weekday and a few agent turns from today.
        let briefSource = BriefSource(sessions: sessions, signals: signals, meetingsRoot: sampleBriefMeetings(),
                                      activity: FixedBriefActivity(events: sampleActivity))

        // The Timeline, from made-up entries.
        let journal = JournalTimelineModel(entries: Self.sampleJournal(), now: Date())
        func timeline(_ open: String? = nil, model journal: JournalTimelineModel) -> some View {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.section = .timeline
            if let open { journal.show(day: open) }
            return IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(chat),
                                     meetings: meetings, journal: journal, actions: .none)
                .frame(width: 780, height: 620).panel()
        }
        render(timeline(model: journal), to: dir, "timeline")
        render(timeline(model: journal), to: dir, "timeline-light", scheme: .light)
        render(timeline(JournalDay.key(Date()), model: journal), to: dir, "timeline-day")
        journal.close()
        render(timeline(model: JournalTimelineModel(entries: [])), to: dir, "timeline-empty")

        renderUsage(to: dir)

        var patterned = config
        patterned.chat.background = "paws"
        // The same pages in a real window, so the screenshots show the title bar, selection and glass as they are.
        // Automations needs the app's settings model; this one is built from sample automations in a temp folder.
        let settingsModel = sampleSettings(chat: chat, config: patterned)
        settingsModel.capture = ScreenAPI(service: CaptureService(store: capturesStore, config: { ConfigStore.shared.config.screenCapture }))
        ConfigStore.shared.usePreview(patterned)
        renderDashboards(to: dir, chat: chat, sessions: sessions, signals: signals, tasks: tasks, meetings: meetings, settings: settingsModel)
        for section in IronPetSection.allCases where section != .dashboard && section != .time {
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                for collapsed in [false, true] {
                    // A throwaway suite, so rendering never changes the user's saved sidebar state.
                    let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
                    model.sidebarCollapsed = collapsed
                    model.section = section
                    let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(chat),
                                                 meetings: meetings, settings: settingsModel, actions: .none)
                    renderWindow(model: model, session: chat, content: view, to: dir,
                                 "real-\(section.rawValue)-\(suffix)\(collapsed ? "-collapsed" : "")", scheme: scheme)
                    if collapsed, section == .agents {
                        // The rail label for Tasks, the fifth icon: 56 pt below the top, then 42 pt per icon.
                        model.hoverRail(RailTip(name: "Tasks", shortcut: "⌘5", frame: CGRect(x: 36, y: 224, width: 40, height: 38)),
                                        hovering: true)
                        renderWindow(model: model, session: chat, content: view, to: dir,
                                     "real-\(section.rawValue)-\(suffix)-collapsed-tip", scheme: scheme)
                        model.clearRailTip()
                    }
                }
            }
        }
        renderMemorySection(chat: chat, sessions: sessions, signals: signals, tasks: tasks, meetings: meetings, settings: settingsModel,
                            to: dir)
        // A reply with every text block, in a real window, to check the markdown in both appearances.
        let markdownChat = ChatSession(restore: false)
        markdownChat.loadPreview(.markdown)
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.sidebarCollapsed = true
            model.section = .chat
            let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(markdownChat),
                                         meetings: meetings, settings: settingsModel, actions: .none)
            renderWindow(model: model, session: markdownChat, content: view, to: dir, "real-chat-markdown-\(suffix)", scheme: scheme)
        }
        // Text size presets in the ironpet window: Chat (markdown) and Inbox at Small, Large and Extra Large.
        for size in [Config.Window.TextSize.small, .large, .extraLarge] {
            var sized = patterned
            sized.window.textSize = size.rawValue
            ConfigStore.shared.usePreview(sized)
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                let chatModel = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
                chatModel.sidebarCollapsed = true
                chatModel.section = .chat
                let chatView = IronPetWindowView(model: chatModel, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(markdownChat),
                                                 meetings: meetings, settings: settingsModel, actions: .none)
                renderWindow(model: chatModel, session: markdownChat, content: chatView, to: dir, "real-chat-markdown-text-\(size.rawValue)-\(suffix)", scheme: scheme)
                if size == .extraLarge {
                    let inboxModel = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
                    inboxModel.sidebarCollapsed = false
                    inboxModel.section = .inbox
                    let inboxView = IronPetWindowView(model: inboxModel, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(chat),
                                                      meetings: meetings, settings: settingsModel, actions: .none)
                    renderWindow(model: inboxModel, session: chat, content: inboxView, to: dir, "real-inbox-text-\(size.rawValue)-\(suffix)", scheme: scheme)
                }
            }
        }
        ConfigStore.shared.usePreview(patterned)
        // Settings → Screen: the controls only, with a hint that points at the Screen section.
        var screenOn = patterned
        screenOn.screenCapture.enabled = true
        screenOn.screenCapture.ocr = true
        screenOn.screenCapture.excludedApps = ["com.apple.Notes"]
        ConfigStore.shared.usePreview(screenOn)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(ScreenSettings(model: settingsModel).frame(width: 560, height: 900).panel(), to: dir, "settings-screen" + suffix, scheme: scheme)
        }
        // Settings → Inbox: the scan and the review on, with screen text on, and with both off.
        for (name, scanOn) in [("settings-inbox", true), ("settings-inbox-off", false)] {
            var inbox = screenOn
            inbox.tasks.inboxScan = scanOn
            inbox.tasks.inboxScanScreen = scanOn
            inbox.tasks.inboxReview = scanOn
            ConfigStore.shared.usePreview(inbox)
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(InboxSettings(model: settingsModel).frame(width: 560, height: 640).panel(), to: dir, name + suffix, scheme: scheme)
            }
        }
        // Settings → Devices with a QR code on screen, a phone and a Mac that paired to this Mac (one reachable, one not), and a Mac
        // this Mac paired to.
        if let database = try? Database(path: nil, migrations: AppMigrations.all) {
            var remoteOn = patterned
            remoteOn.remote = .init(enabled: true, port: Config.Remote.defaultPort, address: "", machineName: "Studio Mac")
            ConfigStore.shared.usePreview(remoteOn)
            let service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()))
            let now = Date()
            for (index, (name, kind, ago)) in [("iPhone", SyncPeerKind.phone, 30.0), ("Mac mini", .mac, 3 * 3600.0), ("Studio PC", .windows, 90.0), ("Office laptop", .windows, 2 * 86_400.0)].enumerated() {
                let device = RemoteDevice(id: UUID().uuidString, name: name, created: now.addingTimeInterval(-86_400 * Double(12 - index * 4)),
                                          lastSeen: now.addingTimeInterval(-ago), origin: "100.101.102.103", publicKey: nil, nodeID: "node_preview\(index)", kind: kind)
                try? service.store.add(device, tokenHash: RemoteHash.hex(device.id))
                service.store.touch(device.id, at: now.addingTimeInterval(-ago), origin: device.origin)
                try? service.store.peers.recordSuccess(SyncPeerRecord(nodeID: "node_preview\(index)", name: name, kind: kind, direction: .inbound, deviceID: device.id),
                                                       at: now.addingTimeInterval(-ago))
            }
            try? service.store.peers.recordSuccess(SyncPeerRecord(nodeID: "node_preview_air", name: "MacBook Air", kind: .mac, direction: .outbound,
                                                                  deviceID: "preview-air", endpoint: URL(string: "https://192.168.68.60:47833")),
                                                   at: now.addingTimeInterval(-40))
            // Run commands and change files: on for the phone, off for the Mac that paired to this Mac and for the Mac this Mac paired to (its hidden token row).
            if let phone = service.store.devices().first(where: { $0.kind == .phone }) { service.setControlAccess(phone.id, granted: true) }
            // Full control: on for one desktop app on another computer, off for the other. A phone and a Mac have no such switch.
            if let studio = service.store.devices().first(where: { $0.name == "Studio PC" }) { service.setFullControlAccess(studio.id, granted: true) }
            try? service.store.add(RemoteDevice(id: UUID().uuidString, name: "MacBook Air", created: now, nodeID: "node_preview_air", kind: .mac),
                                   tokenHash: RemoteHash.hex("preview-air-token"))
            // The summary of the first sync with the phone and with the Mac this one paired to (#796).
            let phoneSummary = SyncSummary(added: ["inbox": 12, "chats": 4, "pages": 3, "meetings": 2], merged: .init(pet: true, pages: 2, agents: 1))
            service.store.peers.openSummary(nodeID: "node_preview0", at: now)
            service.store.peers.addToSummary(phoneSummary, nodeID: "node_preview0", at: now)
            // The job host picker: this Mac and the Mac it paired to, with the Mac this one paired to as the host.
            let jobHost = JobHostAPI(database: database, thisName: { "Studio Mac" })
            if let air = jobHost.choices().first(where: { $0.node == "node_preview_air" }) { jobHost.setHost(air.node) }
            let controller = RemoteController(preview: service, settings: SettingsAPI.live, bubbles: BubbleStore(), status: .listening(port: Config.Remote.defaultPort),
                                            interfaces: [.init(name: "en0", ip: "192.168.68.51"), .init(name: "utun5", ip: "100.96.0.2"), .init(name: "bridge100", ip: "192.168.64.1")],
                                            jobHost: jobHost)
            controller.startPairing()
            settingsModel.remote = controller
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(RemoteSettings(model: settingsModel).frame(width: 560, height: 1240).panel(), to: dir, "settings-devices" + suffix, scheme: scheme)
            }
            // Pair with another Mac: waiting for Allow, and a refusal.
            let link = "ironpet://pair?u=https://192.168.68.60:47833&c=KX7P-29QD&f=3f9a"
            for (name, phase) in [("waiting", PairMacSheet.Phase.waiting),
                                  ("failed", .failed("Studio Mac already syncs with this Mac, because it paired to this Mac."))] {
                render(PairMacSheet(remote: controller, link: link, phase: phase).panel(), to: dir, "settings-devices-pair-mac-" + name, scheme: .light)
            }
            // A saved Tailscale name while Tailscale is not connected: the page says it waits and listens on 127.0.0.1 only.
            var waiting = patterned
            waiting.remote = .init(enabled: true, port: Config.Remote.defaultPort, address: "mac-test.example-tail.ts.net", machineName: "Studio Mac")
            ConfigStore.shared.usePreview(waiting)
            let waitingController = RemoteController(preview: service, settings: SettingsAPI.live, bubbles: BubbleStore(), status: .listening(port: Config.Remote.defaultPort),
                                                     interfaces: [.init(name: "en0", ip: "192.168.68.51")], jobHost: jobHost)
            settingsModel.remote = waitingController
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(RemoteSettings(model: settingsModel).frame(width: 560, height: 700).panel(), to: dir, "settings-devices-waiting" + suffix, scheme: scheme)
            }
        }
        // Settings → Memory with sample notes and recent changes, and with nothing learned yet.
        ConfigStore.shared.usePreview(patterned)
        let memoryFolder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-memory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: memoryFolder) }
        for (name, sample) in [("settings-memory", true), ("settings-memory-empty", false)] {
            let model = sampleMemory(in: memoryFolder.appendingPathComponent(name), filled: sample)
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(MemorySettingsBody(memory: model, listsAgents: false).frame(width: 560, height: sample ? 500 : 500).panel(),
                       to: dir, name + suffix, scheme: scheme)
            }
        }
        // Settings → Prompts: the chat context with an edit of the user's and a newer default waiting, so the update notice shows.
        // The prompt files are in a temp folder, and the default is changed for the render only.
        let promptFolder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-prompts-\(UUID().uuidString)")
        let shippedDefault = PromptStore.defaultText
        let savedFolder = PromptStore.directory
        PromptStore.directory = promptFolder
        if let shipped = Prompts.defaultText("chat-preamble") {
            PromptStore.save("chat-preamble", text: shipped.replacingOccurrences(of: "Be concise", with: "Keep replies short"))
            PromptStore.defaultText = { id in id == "chat-preamble" ? shipped.replacingOccurrences(of: "Be concise", with: "Keep replies brief, one idea each") : shippedDefault(id) }
        }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(PromptsSettingsBody(api: PromptsAPI()).frame(width: 560, height: 1000).panel(), to: dir, "settings-prompts" + suffix, scheme: scheme)
        }
        PromptStore.defaultText = shippedDefault
        PromptStore.directory = savedFolder
        try? FileManager.default.removeItem(at: promptFolder)
        // Settings → Writing style: made-up rules for Slack, a mail website and all apps, one paused and one edited, unfiltered and
        // filtered by Slack.
        let writingStyle = sampleWritingStyle()
        settingsModel.writingStyle = writingStyle
        let slackScope = WritingRuleScope.app(bundleId: "com.tinyspeck.slackmacgap")
        let runs = sampleReplyRuns()
        writingStyle.replyRuns = { runs }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(Form { RecentDraftsSection(runs: runs, inspected: .constant(nil)) }.formStyle(.grouped).frame(width: 560, height: 420).panel(),
                   to: dir, "settings-writing-recent-drafts" + suffix, scheme: scheme)
            render(RecentDraftDetails(run: runs[0]) {}.panel(), to: dir, "settings-writing-draft-details" + suffix, scheme: scheme)
        }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(WritingStyleSettingsBody(api: writingStyle).frame(width: 560, height: 640).panel(), to: dir, "settings-writing" + suffix, scheme: scheme)
            render(WritingStyleSettingsBody(api: writingStyle, filter: slackScope).frame(width: 560, height: 480).panel(),
                   to: dir, "settings-writing-slack" + suffix, scheme: scheme)
        }
        // Settings → Voice with voice notes on: the speech section has no Speak replies picker.
        var speechOn = patterned
        speechOn.voice.enabled = true
        ConfigStore.shared.usePreview(speechOn)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(VoiceSettings(model: settingsModel).frame(width: 560, height: 1500).panel(), to: dir, "settings-voice" + suffix, scheme: scheme)
        }
        // Settings → Voice on this Mac with Whisper Turbo: downloaded and chosen with Serbian dictation, then compiling for the first time.
        var whisperOn = patterned
        whisperOn.voice.provider = .onDevice
        whisperOn.voice.transcriptionModel = .whisperTurbo
        ConfigStore.shared.usePreview(whisperOn)
        let whisperSuite = UserDefaults(suiteName: "ironpet.preview.whisper")!
        func whisperModels(_ whisper: OnDeviceVoiceModels.State) -> OnDeviceVoiceModels {
            let models = OnDeviceVoiceModels(defaults: whisperSuite, engine: nil, download: { _, _ in }, filesPresent: { _ in true },
                                             deleteFiles: { _ in }, bytesOnDisk: Self.sampleBytes)
            models.setStatesForPreview([.transcription: .ready, .speech: .ready, .whisper: whisper])
            return models
        }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(Form { OnDeviceVoiceSection(models: whisperModels(.ready)) }.formStyle(.grouped).frame(width: 560, height: 560).panel(),
                   to: dir, "settings-voice-whisper" + suffix, scheme: scheme)
            render(Form { OnDeviceVoiceSection(models: whisperModels(.downloading(fraction: 0.42))) }.formStyle(.grouped).frame(width: 560, height: 560).panel(),
                   to: dir, "settings-voice-whisper-downloading" + suffix, scheme: scheme)
        }
        // The same pane with Supertonic-3: not downloaded, then downloaded and chosen with German dictation. Every row shows its
        // description, grades, speed bars and size, and the "?" in the header opens the legend.
        let supertonicSuite = UserDefaults(suiteName: "ironpet.preview.supertonic")!
        func supertonicModels(_ supertonic: OnDeviceVoiceModels.State) -> OnDeviceVoiceModels {
            let models = OnDeviceVoiceModels(defaults: supertonicSuite, engine: nil, download: { _, _ in }, filesPresent: { _ in true },
                                             deleteFiles: { _ in }, bytesOnDisk: Self.sampleBytes)
            models.setStatesForPreview([.transcription: .ready, .speech: .ready, .whisper: .notDownloaded, .supertonic: supertonic])
            return models
        }
        var supertonicOn = whisperOn
        supertonicOn.voice.transcriptionModel = .parakeetUltra
        supertonicOn.speech.choose(onDeviceModel: .supertonic3)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            ConfigStore.shared.usePreview(whisperOn)
            render(Form { OnDeviceVoiceSection(models: supertonicModels(.notDownloaded)) }.formStyle(.grouped).frame(width: 600, height: 900).panel(),
                   to: dir, "settings-voice-supertonic-not-downloaded" + suffix, scheme: scheme)
            ConfigStore.shared.usePreview(supertonicOn)
            render(Form { OnDeviceVoiceSection(models: supertonicModels(.ready)) }.formStyle(.grouped).frame(width: 600, height: 900).panel(),
                   to: dir, "settings-voice-supertonic" + suffix, scheme: scheme)
            render(RatingsLegendView().padding(16).frame(width: 340).panel(), to: dir, "settings-voice-legend" + suffix, scheme: scheme)
        }
        // The desktop helper's log window, with and without requests.
        let logRows = [
            DesktopHelperLog.Row(id: "0", source: "Spoken", time: "2:30 PM", ago: "11 min ago", words: "play chess until the game ends",
                                 actions: ["move the pawn to e4", "Compacted the earlier steps (about 61,000 tokens to 2,400)", "wait 20 s: woke on change"],
                                 steps: [DesktopStepRecord(step: 41, firstToken: 0.6, model: 1.3, actions: 0.3, settle: 0.45, picture: 0.07,
                                                           usage: DesktopUsage(input: 700, output: 90, cacheRead: 8_200, cacheWrite: 650)).line],
                                 cost: "Cost so far about $0.08 (estimate)", ending: "Running for 11 min", answer: nil),
            DesktopHelperLog.Row(id: "1", source: "Spoken", time: "2:41 PM", ago: "just now", words: "close the tab", actions: [], ending: "Running", answer: nil),
            DesktopHelperLog.Row(id: "2", source: "Spoken", time: "2:40 PM", ago: "1 min ago", words: "why did the build fail",
                                 actions: ["passed the request to Bunny: needs an answer"], ending: "Handed over to Bunny", answer: "Passed to Bunny"),
            DesktopHelperLog.Row(id: "d1", source: "Spoken", time: "2:39 PM", ago: "2 min ago", words: "Mm-hmm.", actions: [],
                                 ending: "Dropped by the voice gate (noise 0.97)", answer: nil),
            DesktopHelperLog.Row(id: "3", source: "Sent by the main agent", time: "2:36 PM", ago: "5 min ago", words: "click Merge in the open PR",
                                 actions: ["press \"Merge\""],
                                 steps: [DesktopStepRecord(step: 1, firstToken: 0.62, model: 1.9, actions: 0.4, settle: 0.45, picture: 0.07,
                                                           usage: DesktopUsage(input: 1_820, output: 96, cacheRead: 0, cacheWrite: 7_410)).line,
                                         DesktopStepRecord(step: 2, firstToken: 0.58, model: 1.21, actions: 0.31, settle: 0.42, picture: 0.06,
                                                           usage: DesktopUsage(input: 640, output: 85, cacheRead: 7_912, cacheWrite: 702)).line],
                                 ending: "Failed", answer: "No Merge button."),
            DesktopHelperLog.Row(id: "d2", source: "Spoken", time: "2:33 PM", ago: "8 min ago", words: "Bon appétit", actions: [],
                                 ending: "Dropped by the voice gate (noise 0.91)", answer: nil),
            DesktopHelperLog.Row(id: "4", source: "Spoken", time: "2:29 PM", ago: "12 min ago", words: "open Calendar",
                                 actions: ["open_app \"Calendar\"", "press \"Today\""], ending: "Done", answer: "Opened.")]
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(HelperLogView(model: HelperLogModel(rows: logRows)).frame(width: 640, height: 520).panel(), to: dir, "helper-log" + suffix, scheme: scheme)
            render(HelperLogView(model: HelperLogModel()).frame(width: 640, height: 240).panel(), to: dir, "helper-log-empty" + suffix, scheme: scheme)
        }
        // Settings → Models: nothing downloaded, one download running, and everything downloaded with Whisper chosen.
        let modelsSuite = UserDefaults(suiteName: "ironpet.preview.models")!
        func modelsPage(_ states: [OnDeviceVoiceModels.Kind: OnDeviceVoiceModels.State]) -> ModelsSettings {
            let models = OnDeviceVoiceModels(defaults: modelsSuite, engine: nil, download: { _, _ in }, filesPresent: { _ in true },
                                             deleteFiles: { _ in }, bytesOnDisk: Self.sampleBytes)
            models.setStatesForPreview(states)
            return ModelsSettings(model: settingsModel, models: models)
        }
        let nothing = Dictionary(uniqueKeysWithValues: OnDeviceVoiceModels.Kind.allCases.map { ($0, OnDeviceVoiceModels.State.notDownloaded) })
        var downloading = nothing
        downloading[.whisper] = .downloading(fraction: 0.42)
        let everything = Dictionary(uniqueKeysWithValues: OnDeviceVoiceModels.Kind.allCases.map { ($0, OnDeviceVoiceModels.State.ready) })
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            ConfigStore.shared.usePreview(whisperOn)
            render(modelsPage(nothing).frame(width: 640, height: 1500).panel(), to: dir, "models-none" + suffix, scheme: scheme)
            render(modelsPage(downloading).frame(width: 640, height: 1500).panel(), to: dir, "models-downloading" + suffix, scheme: scheme)
            render(modelsPage(everything).frame(width: 640, height: 1500).panel(), to: dir, "models-in-use" + suffix, scheme: scheme)
        }
        // Settings → Permissions with one permission in each state.
        settingsModel.permissions = PermissionsAPI(probe: SamplePermissionProbe(), opener: UnsupportedURLOpener(), appInfo: UnsupportedAppInfo())
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(PermissionsSettings(model: settingsModel).frame(width: 560, height: 760).panel(), to: dir, "settings-permissions" + suffix, scheme: scheme)
        }
        // Voice with the microphone denied: the status line under the switches.
        settingsModel.permissions = PermissionsAPI(probe: SamplePermissionProbe(microphone: .denied), opener: UnsupportedURLOpener(), appInfo: UnsupportedAppInfo())
        settingsModel.permissionRows = [PermissionRow(permission: .microphone, status: .denied)]
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(VoiceSettings(model: settingsModel).frame(width: 560, height: 520).panel(), to: dir, "settings-voice-microphone-denied" + suffix, scheme: scheme)
        }
        // Settings → Keyboard shortcuts with a few changed rows, a macOS warning and a switched off one, and the picker open on "voice".
        var customKeys = patterned
        customKeys.voice.enabled = true
        KeyboardShortcuts.set("app.newChat", "cmd+shift+n", in: &customKeys)
        KeyboardShortcuts.set("dictation", "ctrl+opt+k", in: &customKeys)
        KeyboardShortcuts.set("captureWindow", "cmd+space", in: &customKeys)
        KeyboardShortcuts.set("window.sidebarRow", "ctrl+opt", in: &customKeys)
        KeyboardShortcuts.set("memory.back", "", in: &customKeys)
        ConfigStore.shared.usePreview(customKeys)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(KeyboardShortcutsSettings(model: settingsModel).frame(width: 560, height: 2600).panel(), to: dir, "settings-shortcuts" + suffix, scheme: scheme)
            render(Form {
                Section("Shortcuts") {
                    ShortcutLink(title: "Open chat", id: "chat", model: settingsModel)
                    ShortcutLink(title: "Ask about front window", id: "captureWindow", model: settingsModel)
                    ShortcutLink(title: "Copy version", id: "copyVersion", model: settingsModel)
                }
            }.formStyle(.grouped).frame(width: 560, height: 220).panel(), to: dir, "settings-shortcuts-link" + suffix, scheme: scheme)
            let rows = SidebarRow.rows(sections: [.chat, .agents, .memory, .inbox], dashboards: [], count: { _ in 0 })
            let commands = ActionPickerCommands.make(rows: rows, config: customKeys, window: IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard),
                                                     app: PickerAppActions(), chatOpen: true, find: {}, textSize: { _ in })
            let picker = ActionPickerModel(commands: commands, defaults: UserDefaults(suiteName: "ironpet-previews-picker") ?? .standard, dismiss: {})
            picker.query = "voice"
            render(ZStack { ChatBackdrop(); ActionPickerView(model: picker) }.frame(width: 720, height: 420).panel(), to: dir, "action-picker" + suffix, scheme: scheme)
        }
        // The whole Settings window over the chat background.
        ConfigStore.shared.usePreview(patterned)
        for tab in ["general", "screen", "writing", "desktop"] {
            settingsModel.tab = tab
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(SettingsView(model: settingsModel).frame(height: 600), to: dir, "settings-window-\(tab)" + suffix, scheme: scheme)
            }
        }
        // General at full height, so the App section with Pet size shows.
        settingsModel.tab = "general"
        render(SettingsView(model: settingsModel).frame(height: 2100), to: dir, "settings-window-general-tall", scheme: .dark)
        // The detail pages of Screen, Transcripts and Automations, and the automation log window, as cards.
        let slackCapture = capturesStore.recent(limit: 50).first
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(ScreenCaptureDetail(title: slackCapture.map { "\($0.appName): \(ScreenSectionText.windowLabel($0))" } ?? "Slack: ana (DM) - Acme",
                                       app: slackCapture?.appName ?? "Slack", at: slackCapture?.at ?? Date(),
                                       text: slackCapture?.text ?? "Ana\nCan you review PR 4649 before lunch?", onBack: {})
                .frame(width: 780, height: 460).panel(), to: dir, "screen-detail" + suffix, scheme: scheme)
            render(TranscriptsView(meetings: meetings, focus: .constant(meetingLibrary.meetings.first?.id))
                .frame(width: 780, height: 560).panel(), to: dir, "transcript-detail" + suffix, scheme: scheme)
            // The second meeting was recorded on another device and its audio has not synced yet (sync step 7c).
            meetingLibrary.elsewhereIDs = { _ in ["2026-11-13-1400"] }
            meetingLibrary.loadNow()
            render(TranscriptsView(meetings: meetings, focus: .constant("2026-11-13-1400"))
                .frame(width: 780, height: 560).panel(), to: dir, "transcript-detail-audio-waiting" + suffix, scheme: scheme)
            meetingLibrary.elsewhereIDs = { _ in [] }
            meetingLibrary.loadNow()
            render(AutomationsSettings(model: settingsModel).frame(width: 780, height: 1100).panel(), to: dir, "automations" + suffix, scheme: scheme)
            render(AutomationsSettings(model: settingsModel, open: settingsModel.automations?.automations.first?.id).frame(width: 780, height: 640).panel(),
                   to: dir, "automation-detail" + suffix, scheme: scheme)
            render(AutomationsSettings(model: settingsModel, open: "work-feeder").frame(width: 780, height: 640).panel(),
                   to: dir, "automation-detail-device" + suffix, scheme: scheme)
            if let api = settingsModel.automations, let github = api.automations.first(where: { $0.id == AutomationDefaults.githubID }) {
                render(EditSheet(api: api, automation: github, done: {}).panel(), to: dir, "automation-edit-host" + suffix, scheme: scheme)
            }
            if let api = settingsModel.automations {
                let logModel = AutomationLogModel()
                logModel.api = api
                logModel.reload()
                logModel.selection = logModel.logs.first { $0.outcome == "failed" }?.id
                render(AutomationLogView(model: logModel).frame(width: 860, height: 520).panel(), to: dir, "automation-logs" + suffix, scheme: scheme)
            }
        }
        // The spoken message pill while it listens and while it transcribes.
        let pills: [(SpokenMessageRecorder.State, String?, String)] = [(.listening, nil, "listening"), (.transcribing, "What's going on with my jobs?", "transcribing")]
        for (state, heard, name) in pills {
            let recorder = SpokenMessageRecorder()
            recorder.loadPreview(state: state, heard: heard)
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                render(VoicePillView(recorder: recorder, petName: "Ghost", onEnd: {}).padding(16),
                       to: dir, "voice-pill-\(name)" + suffix, scheme: scheme)
            }
        }
        let speakingPlayer = SpeechPlayer()
        let speaking = ChatSession(restore: false, speech: speakingPlayer)
        speaking.loadPreview(.done)
        if let reply = speaking.items.last(where: { if case .assistant = $0.kind { true } else { false } }) {
            speakingPlayer.loadPreview(speaking: reply.id)
        }
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.sidebarCollapsed = true
            model.section = .chat
            let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(speaking),
                                         meetings: meetings, settings: settingsModel, actions: .none)
            renderWindow(model: model, session: speaking, content: view, to: dir, "real-chat-speaking-\(suffix)", scheme: scheme)
        }
        ConfigStore.shared.usePreview(config)

        let done = BubbleDraft(id: "done", symbol: AgentStatus.done.symbol, tint: AgentStatus.done.bubbleTint, title: "demo-app: Done",
                          subtitle: "Claude Code", body: "Edited 3 files · Fixed the flaky login test.",
                          actions: [.init("open", "Open in iTerm", style: .primary) {}])
        let approval = BubbleDraft(id: "approval", symbol: "hand.raised.fill", tint: .orange, title: "\(name) wants to: Run this command?",
                              body: "npm test -- login --runInBand",
                              actions: [.init("allow", "Allow", style: .primary) {}, .init("deny", "Deny", style: .destructive) {},
                                        .init("open-chat", "Open chat") {}])
        let remoteApproval = Announcer.automationBubble(
            AppDelegate.desktopApprovalNotice(DesktopApproval(title: "press Return in Notes", detail: "The agent asked the Mac Studio to send the note.", runsOn: "Mac Studio"), decide: { _ in }),
            dismiss: {}, open: nil)
        render(PetScene(atlas: atlas, row: .waiting, frame: 0, bubbles: [remoteApproval]), to: dir, "approval-runs-on")
        renderDesktopAvatar(to: dir)
        let water = AutomationMigration.reminders[0]
        let reminder = BubbleDraft(id: "reminder", symbol: water.symbol, tint: .cyan, title: water.title,
                              subtitle: "Your agent is still working, good moment for it.", body: water.body,
                              actions: [.init("done", "Done", style: .primary) {}, .init("snooze", "Snooze 10 min") {}])
        render(PetScene(atlas: atlas, row: .drinking, frame: 3, bubbles: [reminder]), to: dir, "reminder")
        for (kind, automation) in [(Brief.Kind.brief, RetiredBuiltIns.morningBrief()), (.recap, RetiredBuiltIns.dayRecap())] {
            let bubble = Announcer.briefBubble(briefSource.build(kind, weekdays: AutomationDefaults.weekdays), automation: automation,
                                               now: Date(), open: {})
            render(PetScene(atlas: atlas, row: .waiting, frame: 0, bubbles: [bubble]), to: dir, "bubble-\(kind.rawValue)")
        }

        let left = Date().addingTimeInterval(-62 * 60)
        let window = DateInterval(start: left, end: Date())
        func event(_ kind: ActivityEvent.Kind, _ ref: String, _ title: String, detail: String = "", minutes: Double,
                   extra: [String: String] = [:]) -> ActivityEvent {
            ActivityEvent(at: left.addingTimeInterval(minutes * 60), kind: kind, ref: ref, title: title, detail: detail,
                          url: kind == .alertOpened ? URL(string: "https://github.com") : nil, extra: extra)
        }
        let away = [
            event(.sessionNeedsInput, "claude:1", "demo-app", minutes: 40),
            event(.alertOpened, "automation:gh:84", "Fix the login redirect", detail: "irtaza/ironpet #84", minutes: 22,
                  extra: ["label": "CI failed"]),
            event(.sessionDone, "codex:2", "api", minutes: 10),
            event(.sessionDone, "claude:3", "website", minutes: 30),
            event(.meetingSummary, "/m/summary.md", "2026-11-17 10-00 Standup", minutes: 50),
        ]
        func welcome(_ events: [ActivityEvent]) -> BubbleDraft {
            Announcer.digestBubble(ActivityDigest.build(events: events, window: window), id: WelcomeBack.bubbleID,
                                   title: "Welcome back", subtitle: Announcer.awayText(window.duration), petName: "Ghost",
                                   open: { _ in }, showAll: {})
        }
        for scheme in [ColorScheme.dark, .light] {
            let suffix = scheme == .dark ? "" : "-light"
            render(PetScene(atlas: atlas, row: .waving, frame: 2, bubbles: [welcome(away)]), to: dir, "welcome-back\(suffix)", scheme: scheme)
            render(PetScene(atlas: atlas, row: .idle, frame: 0, bubbles: [welcome([away[2], away[3]])]),
                   to: dir, "welcome-back-single\(suffix)", scheme: scheme)
        }

        // Ghost works, finishes, asks before running a command, then takes a water break; then it loops.
        var shots: [(row: AtlasRow, frame: Int, bubbles: [BubbleDraft], delay: Double)] = []
        func play(_ row: AtlasRow, loops: Int = 1, _ bubbles: [BubbleDraft], holdLast: Double = 0) {
            for _ in 0..<loops {
                for (i, d) in row.durations.enumerated() { shots.append((row, i, bubbles, d)) }
            }
            if holdLast > 0, let last = shots.indices.last { shots[last].delay += holdLast }
        }
        play(.running, loops: 2, [])
        play(.jumping, [done])
        play(.review, loops: 2, [done])
        play(.waiting, loops: 4, [done, approval])
        play(.drinking, [reminder], holdLast: 1.2)
        let canvas = PetScene(atlas: atlas, row: .waiting, frame: 0, bubbles: [done, approval]).fittingSize
        let frames = shots.compactMap { shot in
            snapshot(PetScene(atlas: atlas, row: shot.row, frame: shot.frame, bubbles: shot.bubbles, canvas: canvas, solid: true),
                     wait: 0.02).flatMap { downscale($0, width: 640) }.map { ($0, shot.delay) }
        }
        writeGIF(frames, to: dir.appendingPathComponent("pet.gif"))
    }

    private static func pasteboardHolding(_ text: String) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-preview-\(UUID().uuidString)"))
        board.clearContents()
        board.setString(text, forType: .string)
        return board
    }

    /// The composer's capsule in each of its states.
    private static func renderComposerCapsule(to dir: URL) {
        // The composer's capsule: voice mode while the field is empty, Send once there is text. While voice mode runs the composer is the
        // voice note bar: listening, transcribing, and waiting for the reply (which looks like listening).
        let composerConfig = ConfigStore.shared.config
        var voiceOn = composerConfig
        voiceOn.voice.enabled = true
        ConfigStore.shared.usePreview(voiceOn)
        defer { ConfigStore.shared.usePreview(composerConfig) }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            for (name, typed, spoken, running) in [("empty", "", false, false), ("typed", "summarize the last commit", false, false),
                                                   ("listening", "", true, false), ("running", "", true, true),
                                                   ("transcribing", "", true, false)] {
                let session = ChatSession(restore: false)
                if running { session.loadRunningPreview() } else { session.loadPreview(.done) }
                let model = Self.chatModel(session)
                model.input = typed
                if spoken {
                    let recorder = SpokenMessageRecorder()
                    recorder.loadPreview(state: running ? .waiting : name == "transcribing" ? .transcribing : .listening, heard: "can you check the build on main")
                    model.spokenRecorder = recorder
                    model.spokenActive = true
                    model.spokenInChat = true
                }
                render(ChatView(session: model).frame(width: 520, height: 640).panel(), to: dir, "chat-composer-\(name)" + suffix, scheme: scheme)
            }
        }
    }

    /// The built-in agent's download card: the size before it starts, the progress, a checksum failure and no network.
    private static func renderBuiltinAgent(to dir: URL) {
        let release = BuiltinAgentRelease(tag: "v1.7.0", assetName: "pi-darwin-arm64.tar.gz", assetURL: URL(string: "https://example.test/pi")!,
                                          assetSize: 48_159_938, checksumsURL: URL(string: "https://example.test/sums")!)
        let offer = BuiltinAgentSetup.Offer(release: release, needsRuntime: true, totalBytes: BuiltinAgent.downloadSize(of: release, needsRuntime: true))
        let session = ChatSession(restore: false)
        session.loadPreview(.done)
        let model = Self.chatModel(session)
        let states: [(String, BuiltinAgentSetup.State, BuiltinAgentSetup.Offer?)] = [
            ("offer", .notInstalled, offer),
            ("progress", .installing(.init(phase: "Downloading the built-in agent", fraction: 0.42, detail: "38 MB of 88 MB")), offer),
            ("checksum", .failed(BuiltinAgentError.checksumMismatch.localizedDescription), offer),
            ("offline", .failed(BuiltinAgentError.offline("The Internet connection appears to be offline.").localizedDescription), offer),
        ]
        for (name, state, offer) in states {
            let setup = BuiltinAgentSetup()
            setup.loadPreview(state, offer: offer)
            render(BuiltinAgentCard(session: model, setup: setup).padding(16).frame(width: 520).panel(), to: dir, "builtin-agent-\(name)")
        }
    }

    /// Claude Code's one-click download card: size offer, progress, checksum failure and offline error.
    private static func renderClaudeAgent(to dir: URL) {
        let release = ClaudeAgentRelease(
            version: "2.1.332",
            platform: "darwin-arm64",
            binaryURL: URL(string: "https://example.test/claude")!,
            checksum: String(repeating: "a", count: 64),
            size: 383_795_280
        )
        let offer = ClaudeAgentSetup.Offer(release: release, needsRuntime: true, totalBytes: ClaudeAgent.downloadSize(of: release, needsRuntime: true))
        let session = ChatSession(restore: false)
        session.loadPreview(.done)
        let model = Self.chatModel(session)
        let states: [(String, ClaudeAgentSetup.State, ClaudeAgentSetup.Offer?)] = [
            ("offer", .notInstalled, offer),
            ("progress", .installing(.init(phase: "Downloading Claude Code", fraction: 0.42, detail: "178 MB of 424 MB")), offer),
            ("checksum", .failed(ClaudeAgentError.checksumMismatch.localizedDescription), offer),
            ("offline", .failed(ClaudeAgentError.offline("The Internet connection appears to be offline.").localizedDescription), offer),
        ]
        for (name, state, offer) in states {
            let setup = ClaudeAgentSetup(executableLookup: { nil }, userExecutableLookup: { nil })
            setup.loadPreview(state, offer: offer, source: .notInstalled, needsCLIInstall: true)
            render(ClaudeAgentCard(session: model, setup: setup).padding(16).frame(width: 520).panel(), to: dir, "claude-agent-\(name)")
        }
        // User already has `claude`, but lacks Node 22+: the card must disclose Bun (source, size, SHA-256, destination).
        let bunOnlySetup = ClaudeAgentSetup(executableLookup: { URL(fileURLWithPath: "/usr/local/bin/claude") },
                                            userExecutableLookup: { URL(fileURLWithPath: "/usr/local/bin/claude") })
        bunOnlySetup.loadPreview(.ready(""), offer: nil, source: .userInstalled("/usr/local/bin/claude"), needsCLIInstall: false)
        render(ClaudeAgentCard(session: model, setup: bunOnlySetup).padding(16).frame(width: 520).panel(), to: dir, "claude-agent-bun-only")
    }

    private static func renderChatGPTSignIn(to dir: URL) {
        let store = ConfigStore.shared
        let savedConfig = store.config
        defer { store.usePreview(savedConfig) }

        let builtinSetup = BuiltinAgentSetup()
        builtinSetup.loadPreview(.ready("0.65.2"))

        // Settings → General: OpenAI + Sign in with ChatGPT (signed in) & Anthropic (Max/Ultra credits note).
        for (suffix, scheme) in [("-dark", ColorScheme.dark), ("-light", .light)] {
            var openaiCfg = savedConfig
            openaiCfg.chat.builtinProvider = BuiltinAgentProvider.openai.rawValue
            openaiCfg.chat.builtinOpenAIAuth = BuiltinOpenAIAuth.chatGPT.rawValue
            store.usePreview(openaiCfg)

            let signedIn = ChatGPTAccount(store: .unsupported, deferringLoad: true)
            signedIn.loadPreview(.signedIn(account: "alex@example.com"))
            render(Form { BuiltinAgentSection(setup: builtinSetup, chatGPT: signedIn) }
                .formStyle(.grouped).frame(width: 580, height: 360).panel(),
                   to: dir, "settings-builtin-chatgpt-signed-in" + suffix, scheme: scheme)

            let signedOut = ChatGPTAccount(store: .unsupported, deferringLoad: true)
            signedOut.loadPreview(.signedOut)
            render(Form { BuiltinAgentSection(setup: builtinSetup, chatGPT: signedOut) }
                .formStyle(.grouped).frame(width: 580, height: 360).panel(),
                   to: dir, "settings-builtin-chatgpt-signed-out" + suffix, scheme: scheme)

            let expired = ChatGPTAccount(store: .unsupported, deferringLoad: true)
            expired.loadPreview(.expired(account: "alex@example.com"),
                                error: "Your ChatGPT sign-in expired. Sign in again.")
            render(Form { BuiltinAgentSection(setup: builtinSetup, chatGPT: expired) }
                .formStyle(.grouped).frame(width: 580, height: 360).panel(),
                   to: dir, "settings-builtin-chatgpt-expired" + suffix, scheme: scheme)

            var anthropicCfg = savedConfig
            anthropicCfg.chat.builtinProvider = BuiltinAgentProvider.anthropic.rawValue
            store.usePreview(anthropicCfg)
            render(Form { BuiltinAgentSection(setup: builtinSetup, chatGPT: signedOut) }
                .formStyle(.grouped).frame(width: 580, height: 360).panel(),
                   to: dir, "settings-builtin-anthropic-credits" + suffix, scheme: scheme)
        }
    }

    /// Made-up reply hotkey runs: a written draft, a no-reply and a failure.
    private static func sampleReplyRuns() -> [StoredReplyRun] {
        let now = Date()
        let prompt = """
            Write the reply the user would send to the last message in the conversation below.

            Who is who: the user is Alex. If the last message is the user's own, do not answer it.

            Conversation in Slack, window "Ana (DM)":
            Ana: Can you send the slides tomorrow?
            Alex: Sure, will do.
            Ana: Great, thanks! Anything I should know before the call?

            Answer with the reply only, or NO_REPLY when there is nothing to answer.
            """
        return [
            StoredReplyRun(id: 3, app: "com.tinyspeck.slackmacgap", appName: "Slack", title: "Ana (DM)", at: now.addingTimeInterval(-120),
                           prompt: prompt, answer: "Just the budget numbers on slide 4. I'll flag them in the call.",
                           draft: "Just the budget numbers on slide 4. I'll flag them in the call.", outcome: .written, detail: nil),
            StoredReplyRun(id: 2, app: "com.apple.mail", appName: "Mail", title: "Invoice 2214", at: now.addingTimeInterval(-3_600),
                           prompt: prompt, answer: ReplyDraft.noReplyMarker, draft: nil, outcome: .noReply, detail: nil),
            StoredReplyRun(id: 1, app: "com.tinyspeck.slackmacgap", appName: "Slack", title: "#design", at: now.addingTimeInterval(-90_000),
                           prompt: prompt, answer: nil, draft: nil, outcome: .error, detail: "the agent did not answer in time"),
        ]
    }

    /// Made-up writing rules in an in-memory store, with two apps and a website in the scope picker.
    private static func sampleWritingStyle() -> WritingStyleAPI {
        let api = WritingStyleAPI(store: WritingStyleStore())
        let slack = WritingRuleScope.app(bundleId: "com.tinyspeck.slackmacgap")
        let mail = WritingRuleScope.website("mail.example.com")
        let samples: [(String, WritingRuleScope, String?, WritingRuleSource)] = [
            ("Write in English with colleagues", .all, nil, .user),
            ("No em dashes", .all, nil, .user),
            ("Short and casual, no greeting", slack, "Slack", .sent),
            ("Answer in one or two lines, then a question if one is needed", slack, "Slack", .edits),
            ("Lowercase is fine", slack, "Slack", .sent),
            ("Open with \"Hi\" and the first name", mail, nil, .sent),
            ("End emails with a clear question when one is needed", mail, nil, .edits),
            ("Sign off with \"Best, Alex\"", mail, nil, .user),
        ]
        var added: [WritingRule] = []
        for (text, scope, name, source) in samples {
            if let rule = try? api.add(AddWritingRuleRequest(text: text, scope: scope, scopeName: name, source: source)) { added.append(rule) }
        }
        if let lower = added.first(where: { $0.text == "Lowercase is fine" }) { _ = try? api.setEnabled(lower.id, false) }
        if let question = added.first(where: { $0.text.hasPrefix("Answer in one") }) {
            _ = try? api.edit(question.id, text: "Answer in one or two lines, then ask a question if one is needed")
        }
        api.sentScopes = { [WritingScopeOption(scope: .app(bundleId: "com.linear"), name: "Linear")] }
        return api
    }

    private static let sampleDashboardHTML = """
        <h1 style="font-size:1.4rem;margin:0 0 .4rem">Release 1.8</h1>
        <p style="margin:0 0 .6rem">Three checks passed, one is <b>waiting</b>. <a href="https://ironpet.ai">Release notes</a></p>
        <table style="border-collapse:collapse;width:100%"><tr><td>Build</td><td>passed</td></tr><tr><td>Tests</td><td>passed</td></tr><tr><td>Sign</td><td>waiting</td></tr></table>
        """

    /// The one label under the flame on a light and a dark backdrop: at rest by the pet (no flame drawn), beside the pointer with a short
    /// action text, and with a text cut at 28 characters. Drawn by the overlay's own layers.
    private static func renderStatusLabel(to dir: URL) {
        let cases: [(String, String, Bool)] = [
            ("rest", "Listening", false),
            ("pointer", "Clicking \u{201C}Send\u{201D}", true),
            ("cut", DesktopStatusLabel.cut("Clicking \u{201C}Save and continue to the next page\u{201D}"), true),
        ]
        for dark in [false, true] {
            for (name, text, flame) in cases {
                let size = CGSize(width: 320, height: 120)
                let canvas = DesktopOverlayCanvas(frame: CGRect(origin: .zero, size: size))
                canvas.still = true
                let center = CGPoint(x: 160, y: 80)
                if flame { canvas.drawStillFlame(at: center) } else { canvas.anchor = center }
                let width = DesktopOverlayCanvas.statusWidth(of: text)
                let anchor = canvas.statusAnchor ?? center
                canvas.setStatus(text, frame: CGRect(x: anchor.x - width / 2, y: anchor.y - 14 - 6 - DesktopOverlayCanvas.statusHeight,
                                                     width: width, height: DesktopOverlayCanvas.statusHeight))
                guard let context = CGContext(data: nil, width: 640, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                context.setFillColor(dark ? CGColor(gray: 0.11, alpha: 1) : CGColor(gray: 0.95, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 640, height: 240))
                context.scaleBy(x: 2, y: 2)
                canvas.layer?.render(in: context)
                guard let image = context.makeImage() else { continue }
                let file = dir.appendingPathComponent("desktop-status-label-\(name)" + (dark ? "" : "-light") + ".png")
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
                print("wrote \(file.path)")
            }
        }
    }

    /// The helper's avatar in its Listening look at rest, with "Listening" hanging from its resting point. The flame is not in flight.
    /// The second picture is the first frame after mode on: the ring is on and the label comes from `DesktopStatusModel` (S292).
    private static func renderStatusLabelAtRest(to dir: URL) {
        for (dark, ringOn) in [(false, false), (true, false), (false, true), (true, true)] {
            let scheme: ColorScheme = dark ? .dark : .light
            let model = avatarModel(look: .listening, companion: .flame)
            model.micLive = ringOn
            let text = DesktopStatusModel.make(look: model.look, step: nil, modeOn: true, setting: true) ?? "Listening"
            guard let avatar = snapshot(DesktopAvatarView(model: model, time: 0.3).frame(width: 90, height: 90).clipped(), scheme: scheme),
                  let avatarImage = avatar.cgImage else { continue }
            let size = CGSize(width: 320, height: 160)
            let canvas = DesktopOverlayCanvas(frame: CGRect(origin: .zero, size: size))
            canvas.still = true
            let anchor = CGPoint(x: 160, y: 66)
            canvas.anchor = anchor
            let width = DesktopOverlayCanvas.statusWidth(of: text)
            canvas.setStatus(text, frame: CGRect(x: anchor.x - width / 2, y: anchor.y - 14 - 6 - DesktopOverlayCanvas.statusHeight,
                                                        width: width, height: DesktopOverlayCanvas.statusHeight))
            guard let context = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            context.setFillColor(dark ? CGColor(gray: 0.11, alpha: 1) : CGColor(gray: 0.95, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
            context.scaleBy(x: 2, y: 2)
            context.draw(avatarImage, in: CGRect(x: 115, y: 66, width: 90, height: 90))
            canvas.layer?.render(in: context)
            guard let image = context.makeImage() else { continue }
            let file = dir.appendingPathComponent("desktop-status-label-" + (ringOn ? "first-frame" : "at-rest") + "-avatar" + (dark ? "" : "-light") + ".png")
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
            print("wrote \(file.path)")
        }
    }

    /// The label under the flame at the left edge, the middle and the right edge of a display, light and dark: always centred under the
    /// flame, sliding only sideways at an edge (S311).
    private static func renderStatusLabelPlacement(to dir: URL) {
        let displayRect = DesktopRect(x: 0, y: 0, width: 360, height: 120)
        for dark in [false, true] {
            for (name, flameX) in [("left", 14.0), ("middle", 180.0), ("right", 346.0)] {
                let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: displayRect.width, height: displayRect.height))
                canvas.still = true
                let text = "Clicking \u{201C}Send\u{201D}"
                let flame = DesktopRect(x: flameX - 12, y: 30, width: 24, height: 28)
                let size = DesktopPoint(x: Double(DesktopOverlayCanvas.statusWidth(of: text)), y: Double(DesktopOverlayCanvas.statusHeight))
                let frame = DesktopStatusPlacement.frame(flame: flame, size: size, display: displayRect)
                canvas.anchor = CGPoint(x: flameX, y: displayRect.height - 44)
                canvas.setStatus(text, frame: CGRect(x: frame.x, y: displayRect.height - frame.y - frame.height, width: frame.width, height: frame.height))
                guard let context = CGContext(data: nil, width: 720, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                context.setFillColor(dark ? CGColor(gray: 0.11, alpha: 1) : CGColor(gray: 0.95, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 720, height: 240))
                context.scaleBy(x: 2, y: 2)
                canvas.layer?.render(in: context)
                guard let image = context.makeImage() else { continue }
                let file = dir.appendingPathComponent("desktop-status-label-placement-\(name)" + (dark ? "" : "-light") + ".png")
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
                print("wrote \(file.path)")
            }
        }
    }

    /// The one flame (the avatar) on a display backdrop: at an action with the end card beside it on the side facing the middle, near the
    /// right edge with the card on the left, and at rest beside the pet at the first show.
    private static func renderOneFlame(to dir: URL) {
        let size = CGSize(width: 520, height: 200)
        func scene(look: DesktopAvatarLook, flameX: CGFloat, card: DesktopCard?, cardOnLeft: Bool, pet: Bool, scheme: ColorScheme) -> some View {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(scheme == .dark ? Color(white: 0.16) : Color(white: 0.93)).frame(width: size.width, height: size.height)
                if pet {
                    RoundedRectangle(cornerRadius: 18).fill(Color.gray.opacity(0.5)).frame(width: 90, height: 100).offset(x: flameX - 130, y: 70)
                }
                if let flame = snapshot(DesktopAvatarView(model: avatarModel(look: look, companion: .flame), time: 0.3).frame(width: 90, height: 90).clipped(), scheme: scheme)?.cgImage {
                    Image(decorative: flame, scale: 2).frame(width: 90, height: 90).offset(x: flameX - 45, y: 56)
                }
                if let card {
                    if cardOnLeft {
                        HStack { Spacer(minLength: 0); DesktopCardView(card: card).fixedSize() }.frame(width: flameX - 53).offset(y: 64)
                    } else {
                        DesktopCardView(card: card).fixedSize().offset(x: flameX + 53, y: 64)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
        }
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(scene(look: .done, flameX: 150, card: .notice("Opened Calendar"), cardOnLeft: false, pet: false, scheme: scheme), to: dir,
                   "desktop-one-flame-at-target" + suffix, scheme: scheme)
            render(scene(look: .done, flameX: 470, card: .notice("Opened Calendar"), cardOnLeft: true, pet: false, scheme: scheme), to: dir,
                   "desktop-one-flame-right-edge" + suffix, scheme: scheme)
            render(scene(look: .listening, flameX: 220, card: nil, cardOnLeft: false, pet: true, scheme: scheme), to: dir,
                   "desktop-one-flame-at-rest" + suffix, scheme: scheme)
        }
    }

    private static func render(_ view: some View, to dir: URL, _ name: String, scheme: ColorScheme = .dark) {
        guard let rep = snapshot(view, scheme: scheme) else { return }
        let file = dir.appendingPathComponent("\(name).png")
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
        print("wrote \(file.path)")
    }

    /// The helper's avatar in each of its 11 looks and each of its three shapes, and the three cards, light and dark.
    private static func renderDesktopAvatar(to dir: URL) {
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            for companion in Config.DesktopCompanion.allCases {
                for look in DesktopAvatarLook.allCases where look != .off {
                    let model = avatarModel(look: look, companion: companion)
                    render(DesktopAvatarView(model: model, time: 0.3).frame(width: 90, height: 90).clipped().background(Color.gray.opacity(0.25)),
                           to: dir, "desktop-avatar-\(companion.rawValue)-\(look.rawValue)" + suffix, scheme: scheme)
                }
            }
            // The pointer rests on the helper: the x shows and the avatar holds its resting pose, also while it thinks.
            for companion in Config.DesktopCompanion.allCases {
                for look in [DesktopAvatarLook.listening, .thinking] {
                    let model = avatarModel(look: look, companion: companion)
                    model.closeHovered = true
                    render(DesktopAvatarView(model: model, time: 0.3).frame(width: 90, height: 90).clipped().background(Color.gray.opacity(0.25)),
                           to: dir, "desktop-avatar-\(companion.rawValue)-\(look.rawValue)-hovered" + suffix, scheme: scheme)
                }
            }
            // The thinking pulse at its two ends: full opacity at t = 0 and 80 % at t = 0.8, in the same place.
            for (name, time) in [("full", 0.0), ("low", 0.8)] {
                let model = avatarModel(look: .thinking, companion: .flame)
                render(DesktopAvatarView(model: model, time: time).frame(width: 90, height: 90).clipped().background(Color.gray.opacity(0.25)),
                       to: dir, "desktop-avatar-thinking-pulse-\(name)" + suffix, scheme: scheme)
            }
            // The helper rests on either side of the pet, and the x sits on its outer top corner.
            for side in [DesktopHelperSide.left, .right] {
                let model = avatarModel(look: .listening, companion: .flame)
                model.closeHovered = true
                model.side = side
                render(DesktopAvatarView(model: model, time: 0.3).frame(width: 90, height: 90).clipped().background(Color.gray.opacity(0.25)),
                       to: dir, "desktop-avatar-hovered-\(side.rawValue)" + suffix, scheme: scheme)
            }
            let cards: [(String, DesktopCard)] = [("approval", .approval("Send this to Nora?")), ("question", .question("Which Nora do you mean?")),
                                                  ("failure", .failure("There is no Anthropic key. Add one in Settings, under the built-in agent.", offersSettings: true))]
            for (name, card) in cards {
                render(DesktopCardView(card: card).padding(16), to: dir, "desktop-card-\(name)" + suffix, scheme: scheme)
                render(DesktopCardView(card: card, closeHovered: true).padding(16), to: dir, "desktop-card-\(name)-hovered" + suffix, scheme: scheme)
            }
            // The notice at the end of a request, with the x showing.
            let opened = "Opened YouTube."
            let notices: [(String, DesktopRequestOutcome)] = [
                ("answer", DesktopRequestOutcome(reason: .done(.done), check: .passed, summary: "Read the calendar.", answer: "Your next gym session is Tuesday at 18:00.")),
                ("partial", DesktopRequestOutcome(reason: .done(.partial), check: .passed,
                                                  summary: "Opened YouTube in the default profile, not Work. Only one Chrome profile is signed in.")),
                ("not-checked", DesktopRequestOutcome(reason: .done(.done), check: .notRun, summary: opened)),
                ("not-done", DesktopRequestOutcome(reason: .done(.done), check: .failed, summary: "The YouTube page did not open.")),
                ("wrong-result", DesktopRequestOutcome(reason: .done(.wrongResult), check: .failed, summary: "It opened Maps, not Mail.")),
                ("not-found", DesktopRequestOutcome(reason: .done(.notFound), check: .failed, summary: "There is no Merge button.")),
                ("failed", DesktopRequestOutcome(reason: .done(.failed), check: .failed, summary: "The Save button did nothing.")),
                ("stopped-esc", DesktopRequestOutcome(reason: .stopped(by: .esc))),
                ("no-progress", DesktopRequestOutcome(reason: .noProgress(why: "the same click ran three times."), summary: "2 of 5 done.")),
                ("error", DesktopRequestOutcome(reason: .error(message: "The key is missing."))),
                ("money-limit", DesktopRequestOutcome(reason: .moneyLimit(10))),
                ("fast-unchecked", DesktopRequestOutcome(reason: .fastCommand, check: .notRun, summary: "Copied.")),
                ("fast-failed", DesktopRequestOutcome(reason: .fastCommand, check: .failed, summary: "the page did not move.")),
            ]
            for (name, outcome) in notices {
                // Part BB: an end with nothing to say has no card, so there is no picture of it.
                guard let notice = DesktopEndNotice.notice(for: outcome) else { continue }
                let card: DesktopCard = notice.kind == .failure ? .failure(notice.text, offersSettings: false) : .notice(notice.text)
                let file = ["answer", "partial"].contains(name) ? "desktop-card-\(name == "answer" ? "answer" : "notice-\(name)")" : "desktop-card-end-\(name)"
                render(DesktopCardView(card: card, closeHovered: notice.closable).padding(16), to: dir, file + suffix, scheme: scheme)
            }
            // The chip of the running task, which shows by the helper on either side and always has its x.
            let chipTask = DesktopTask(text: "play chess until the game ends", startedAt: Date(timeIntervalSince1970: 0))
            let chip = DesktopTaskChip.make(task: chipTask, now: Date(timeIntervalSince1970: 12 * 60), showTime: true)
            let chipNoTime = DesktopTaskChip.make(task: chipTask, now: Date(timeIntervalSince1970: 12 * 60), showTime: false)
            render(DesktopCardView(card: chip.card).padding(16), to: dir, "desktop-task-chip" + suffix, scheme: scheme)
            render(DesktopCardView(card: chipNoTime.card).padding(16), to: dir, "desktop-task-chip-no-time" + suffix, scheme: scheme)
            for side in [DesktopHelperSide.left, .right] {
                let model = avatarModel(look: .listening, companion: .flame)
                model.side = side
                let avatar = DesktopAvatarView(model: model, time: 0.3).frame(width: 90, height: 90).clipped()
                for (name, shown) in [("", chip), ("-no-time", chipNoTime)] {
                    let chipView = DesktopCardView(card: shown.card)
                    render(HStack(spacing: 6) { if side == .left { chipView; avatar } else { avatar; chipView } }.padding(16).background(Color.gray.opacity(0.25)),
                           to: dir, "desktop-task-chip\(name)-\(side.rawValue)" + suffix, scheme: scheme)
                }
            }
            let longTask = DesktopTask(text: "find the cheapest flight to Lisbon next week and tell me when the price changes", startedAt: Date(timeIntervalSince1970: 0))
            render(DesktopCardView(card: DesktopTaskChip.make(task: longTask, now: Date(timeIntervalSince1970: 75 * 60), showTime: true).card).padding(16),
                   to: dir, "desktop-task-chip-long" + suffix, scheme: scheme)
            let off = DesktopEndNotice.make(for: .modeOff(.call(apps: ["com.google.Chrome"]), taskRunning: true))
            render(DesktopCardView(card: .notice(off.text), closeHovered: off.closable).padding(16),
                   to: dir, "desktop-card-notice-mode-off" + suffix, scheme: scheme)
        }
    }

    /// A model whose state shows `look`.
    static func avatarModel(look: DesktopAvatarLook, companion: Config.DesktopCompanion) -> DesktopAvatarModel {
        let model = DesktopAvatarModel()
        model.companion = companion
        model.modeOn = true
        model.presentation = .popped
        switch look {
        case .off: model.modeOn = false
        case .listening: model.presence = .idle
        case .hearing: model.presence = .listening; model.micLive = true; model.level = 0.6
        case .gotIt: model.presence = .gotIt; model.micLive = true; model.level = 0.3
        case .thinking: model.presence = .onTheWay; model.thinking = true; model.petHead = CGPoint(x: 100, y: 74)
        case .actingClick: model.presence = .clicking; model.micLive = true; model.level = 0.4
        case .actingTyping: model.presence = .typing; model.micLive = true; model.level = 0.5
        case .asking: model.presence = .asking; model.micLive = true; model.level = 0.2
        case .done: model.presence = .finished; model.result = .done
        case .failed: model.presence = .failed; model.result = .failed
        case .stopped: model.presence = .finished; model.result = .stopped
        }
        return model
    }

    /// A chat with every kind of background work, built from made-up events the way the adapter reports them.
    private static func backgroundSession(queued: Bool, work: Bool) -> ChatSession {
        let session = ChatSession(restore: false)
        session.loadPreview(.done)
        let start = Date()
        var clock = start.addingTimeInterval(-760)
        session.backgroundClock = { clock }
        if queued {
            session.turnRunner = { _, _ in }
            _ = session.submitLocal("Check the release notes", files: [], reply: nil)
            _ = session.submitLocal("Then open the PR when the tests pass", files: [], reply: nil)
        }
        guard work else { return session }
        session.handleBackground(.toolStarted(id: "agent-1", summary: "Draft Langfuse prompts RFC"))
        for (index, step) in ["Read docs/prompts/README.md", "Ran `langfuse prompts list --limit 20`", "Ran `gh pr view 5990`"].enumerated() {
            session.handleBackground(.subagentTool(parent: "agent-1", id: "s\(index)", summary: step, ok: index < 2 ? true : nil))
        }
        clock = start.addingTimeInterval(-540)
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .spawned, id: "sh-1", taskType: "shell", description: "Run ChatSession tests", canStop: true)))
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .state, id: "sh-1", summary: "Executed 48 tests, with 0 failures", state: "completed")))
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .spawned, id: "sh-2", taskType: "shell", description: "npm run dev", canStop: true)))
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .spawned, id: "mon-1", taskType: "monitor", description: "Watch IronPet main CI", canStop: false)))
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .spawned, id: "wf-1", taskType: "workflow", description: "Review PR 402", canStop: true)))
        session.handleBackground(.asyncTask(AsyncTaskUpdate(phase: .progress, id: "wf-1", summary: "Summarising review comments", lastToolName: "Grep", toolCalls: 31)))
        session.handleBackground(.toolStarted(id: "agent-2", summary: "Design new IronPet inbox"))
        session.handleBackground(.subagentTool(parent: "agent-2", id: "d1", summary: "Write 01-inbox.html", ok: nil))
        session.handleBackground(.toolFinished(id: "agent-2", ok: false))
        session.syncJobs([Job(id: "job-demo", title: "Run screen review over today's captures", prompt: "review", folder: "/Users/you/code/demo-app", agent: "claude",
                              state: .needsApproval, lastStep: "Run tasks update 412", waitingFor: "Allow ironpet tasks update 412?", created: clock, started: clock)])
        clock = start
        return session
    }

    /// A creator that never finishes, for the pet step while a drawing runs.
    @MainActor private final class PendingPetCreator: PetCreator {
        func create(description: String) async throws -> URL { try await Task.sleep(for: .seconds(3600)); throw CancellationError() }
    }

    /// The welcome, the pet step (idle, drawing, failed) and the ready screen, the latter with every slot filled and one skipped
    /// so the summary shows both row kinds.
    private static func renderOnboarding(to dir: URL) {
        let store = OnboardingStore(file: FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-onboarding.json"))
        let signedOut = ComposioAPI(store: .unsupported, transport: { _ in (Data(), 404) })
        var flow = OnboardingFlow(steps: OnboardingStep.allCases)
        let sheets = PetLibrary.entries(bundled: PetLibrary.bundledFolder, library: PetLibrary.folder, current: nil)
        func petModel() -> PetStepModel {
            let model = PetStepModel(creation: PetCreation(creator: PendingPetCreator()) { _ in "" }, entries: sheets)
            model.reduceMotionOverride = true
            return model
        }
        let welcome = OnboardingModel(flow: flow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        var petFlow = OnboardingFlow(steps: OnboardingStep.implemented)
        while petFlow.current != .pet { petFlow.next() }
        let pickPet = OnboardingModel(flow: petFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        let drawingPet = OnboardingModel(flow: petFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        drawingPet.pet.description = "a red fox with a scarf"
        drawingPet.pet.creationChanged(.creating(description: "a red fox with a scarf"))
        let failedPet = OnboardingModel(flow: petFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        failedPet.pet.description = "a red fox with a scarf"
        failedPet.pet.creationChanged(.failed(description: "a red fox with a scarf", reason: "The agent stopped before it saved a sheet."))
        let answers = ["Claude Code · found on this Mac", "Gmail, Google Calendar", "On this Mac", "On · kept 30 days", nil, "Ghost", "On"]
        for answer in answers {
            flow.next()
            if let answer { flow.answer(answer) } else { flow.skip() }
            // skip() already moved on, so step back onto the slot the next answer belongs to.
            if answer == nil { flow.back() }
        }
        flow.next()
        renderOnboardingApps(to: dir, store: store)
        renderConnections(to: dir)
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(Form { KeychainAccessRow(allow: {}) }.formStyle(.grouped).frame(width: 520).padding(8).background { ChatBackdrop() },
                   to: dir, "settings-telegram-keychain-access-\(suffix)", scheme: scheme)
        }
        let ready = OnboardingModel(flow: flow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        // The Agent step: agents found, none found, the built-in agent, the model pickers and a model list that could not be read.
        let claude = AgentCatalog.agent(id: "claude")!
        let models = [ChatModel(id: "opus", name: "Opus 4.5"), ChatModel(id: "sonnet", name: "Sonnet 4.5 (default)"), ChatModel(id: "haiku", name: "Haiku 4.5 (fast, cheaper)")]
        let claudeOffer = ClaudeAgentSetup.Offer(
            release: ClaudeAgentRelease(version: "2.1.332", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!,
                                        checksum: String(repeating: "a", count: 64), size: 383_795_280),
            needsRuntime: false,
            totalBytes: 383_795_280
        )
        let claudeDownloadSetup = ClaudeAgentSetup(executableLookup: { nil }, userExecutableLookup: { nil })
        claudeDownloadSetup.loadPreview(.notInstalled, auth: .signedOut, offer: claudeOffer, source: .notInstalled)
        let claudeSignedInSetup = ClaudeAgentSetup(executableLookup: { URL(fileURLWithPath: "/tmp/claude") }, userExecutableLookup: { nil })
        claudeSignedInSetup.loadPreview(.ready("2.1.332"), auth: .signedIn(.subscription(label: "Claude Max", email: "alex@example.com")),
                                        source: .managed("2.1.332"))

        let agentScreens: [(String, [ACPAgent], OnboardingAgentModel.Screen, OnboardingModelList, String?, String?, Bool, ClaudeAgentSetup?)] = [
            ("agent-found", [AgentCatalog.agent(id: "codex")!, claude], .pick, .loading, nil, nil, false, nil),
            ("agent-none", [], .pick, .loading, nil, nil, false, nil),
            ("agent-claude-desktop", [], .pick, .loading, nil, nil, true, nil),
            ("agent-claude-download", [], .claude, .loading, nil, nil, true, claudeDownloadSetup),
            ("agent-claude-signed-in", [], .claude, .loading, nil, nil, true, claudeSignedInSetup),
            ("agent-builtin", [], .builtin, .loading, nil, nil, false, nil),
            ("agent-models", [claude], .models, .loaded(models), "sonnet", "haiku", false, nil),
            ("agent-models-unavailable", [claude], .models, .unavailable, nil, nil, false, nil),
        ]
        var agentFlow = OnboardingFlow(steps: OnboardingStep.allCases)
        agentFlow.next()
        for (name, installed, screen, list, chat, summary, hasClaudeDesktop, claudeSetup) in agentScreens {
            let agent = OnboardingAgentModel()
            agent.loadPreview(installed: installed, screen: screen, models: list, chat: chat, summary: summary,
                              hasClaudeDesktop: hasClaudeDesktop, claudeSetup: claudeSetup)
            let model = OnboardingModel(flow: agentFlow, store: store, agent: agent, pet: petModel(), composio: signedOut, openSettings: { _ in })
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                render(OnboardingView(model: model), to: dir, "onboarding-\(name)-\(suffix)", scheme: scheme)
            }
        }
        // The screen step with nothing chosen, and mid-walk with Accessibility granted and Screen Recording pending.
        var screenFlow = OnboardingFlow(steps: OnboardingStep.implemented)
        screenFlow.next()
        screenFlow.next()
        var deps = ScreenStepModel.Dependencies()
        deps.read = { Config.ScreenCapture() }
        deps.write = { _ in }
        deps.request = { _ in }
        deps.open = { _ in }
        let screenChoose = OnboardingModel(flow: screenFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, screen: ScreenStepModel(dependencies: deps), openSettings: { _ in })
        deps.isGranted = { $0 == .accessibility }
        let walkModel = ScreenStepModel(dependencies: deps)
        walkModel.choices.remember = true
        walkModel.choices.readImages = true
        walkModel.confirm()
        walkModel.cancelPolling()
        let screenWalk = OnboardingModel(flow: screenFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, screen: walkModel, openSettings: { _ in })
        // Open at login: the default, and after macOS refused the registration.
        var loginFlow = OnboardingFlow(steps: OnboardingStep.implemented)
        while loginFlow.current != .openAtLogin { loginFlow.next() }
        struct RefusingLoginItem: LoginItemService {
            var isEnabled: Bool { false }
            func register() throws { throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "The app is not in /Applications."]) }
            func unregister() throws {}
        }
        let loginOn = OnboardingModel(flow: loginFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, login: LoginStepModel(), openSettings: { _ in })
        let loginRefused = OnboardingModel(flow: loginFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut,
                                           login: LoginStepModel(service: RefusingLoginItem()), openSettings: { _ in })
        _ = loginRefused.login.confirm()
        // About you: three answers in and the multiple-choice question up, then the summary after all five.
        var aboutFlow = OnboardingFlow(steps: OnboardingStep.allCases)
        for _ in 0..<5 { aboutFlow.next() }
        let asking = OnboardingModel(flow: aboutFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        asking.chooseChip("Meetings and email")
        asking.chooseChip(AboutYou.weekdays9to6)
        asking.chooseChip(AboutYou.quietly)
        for chip in ["Staying on top of email", "Remembering follow-ups", "Tracking tasks across tools"] { asking.chooseChip(chip) }
        let summary = OnboardingModel(flow: aboutFlow, store: store, agent: OnboardingAgentModel(), pet: petModel(), composio: signedOut, openSettings: { _ in })
        summary.chooseChip("Meetings and email")
        summary.chooseChip(AboutYou.weekdays9to6)
        summary.chooseChip(AboutYou.quietly)
        for chip in ["Staying on top of email", "Remembering follow-ups", "Tracking tasks across tools"] { summary.chooseChip(chip) }
        summary.submitDraft()
        summary.draftOther = "Replying to people after meetings, and small promises I make in chat"
        summary.submitDraft()
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(OnboardingView(model: screenChoose), to: dir, "onboarding-screen-\(suffix)", scheme: scheme)
            render(OnboardingView(model: screenWalk), to: dir, "onboarding-screen-permission-\(suffix)", scheme: scheme)
            render(OnboardingView(model: welcome), to: dir, "onboarding-welcome-\(suffix)", scheme: scheme)
            render(OnboardingView(model: asking), to: dir, "onboarding-about-you-\(suffix)", scheme: scheme)
            render(OnboardingView(model: summary), to: dir, "onboarding-about-you-summary-\(suffix)", scheme: scheme)
            render(OnboardingView(model: drawingPet), to: dir, "onboarding-pet-drawing-\(suffix)", scheme: scheme)
            render(OnboardingView(model: failedPet), to: dir, "onboarding-pet-failed-\(suffix)", scheme: scheme)
            render(OnboardingView(model: pickPet), to: dir, "onboarding-pet-\(suffix)", scheme: scheme)
            render(OnboardingView(model: loginOn), to: dir, "onboarding-login-\(suffix)", scheme: scheme)
            render(OnboardingView(model: loginRefused), to: dir, "onboarding-login-refused-\(suffix)", scheme: scheme)
            render(OnboardingView(model: ready), to: dir, "onboarding-ready-\(suffix)", scheme: scheme)
        }
        renderOnboardingVoice(to: dir, store: store)
    }

    /// The Voice step: choosing, downloading with one model done, the API card with an error, and the ready screen while the download runs.
    private static func renderOnboardingVoice(to dir: URL, store: OnboardingStore) {
        let suite = UserDefaults(suiteName: "ironpet.preview.voice")!
        func voiceModels(_ states: [OnDeviceVoiceModels.Kind: OnDeviceVoiceModels.State]) -> OnDeviceVoiceModels {
            let models = OnDeviceVoiceModels(defaults: suite, engine: nil, download: { _, _ in }, filesPresent: { _ in false },
                                             deleteFiles: { _ in }, bytesOnDisk: { _ in 0 })
            models.setStatesForPreview(states)
            return models
        }
        func model(_ models: OnDeviceVoiceModels, answer: String? = nil, ready: Bool = false) -> OnboardingModel {
            var flow = OnboardingFlow(steps: [.welcome, .voice, .ready])
            flow.next()
            if let answer { flow.answer(answer) }
            if ready { flow.next() }
            let pet = PetStepModel(creation: PetCreation(creator: PendingPetCreator()) { _ in "" }, entries: [])
            return OnboardingModel(flow: flow, store: store, agent: OnboardingAgentModel(), pet: pet, composio: ComposioAPI(store: .unsupported, transport: { _ in (Data(), 404) }), openSettings: { _ in }, voiceModels: models)
        }
        let choosing = model(voiceModels([:]))
        choosing.voiceSelection = .onDevice
        let apiError = model(voiceModels([:]))
        apiError.voiceSelection = .api
        apiError.apiURL = "https://api.openai.com/v1"
        apiError.apiError = "The transcription server returned HTTP 401 (check the API key): Incorrect API key"
        let halfway = voiceModels([.transcription: .downloading(fraction: 0.67), .speech: .ready])
        let downloading = model(halfway, answer: OnboardingVoice.onDeviceAnswer)
        let finished = voiceModels([.transcription: .ready, .speech: .ready])
        let done = model(finished, answer: OnboardingVoice.onDeviceAnswer)
        let readyWhileDownloading = model(halfway, answer: OnboardingVoice.onDeviceAnswer, ready: true)
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(OnboardingView(model: choosing), to: dir, "onboarding-voice-choose-\(suffix)", scheme: scheme)
            render(OnboardingView(model: apiError), to: dir, "onboarding-voice-api-error-\(suffix)", scheme: scheme)
            render(OnboardingView(model: downloading), to: dir, "onboarding-voice-downloading-\(suffix)", scheme: scheme)
            render(OnboardingView(model: done), to: dir, "onboarding-voice-ready-to-try-\(suffix)", scheme: scheme)
            render(OnboardingView(model: readyWhileDownloading), to: dir, "onboarding-ready-voice-downloading-\(suffix)", scheme: scheme)
        }
    }

    /// A Composio that answers a list with the apps in `connected` active, each with the email and id given, and everything else initiated.
    private static func composioPreview(connected: [String: [String]] = [:], signedIn: Bool = true) -> ComposioAPI {
        let secrets = ComposioCredentialStore(store: InMemorySecretStore())
        if signedIn { secrets.save(ComposioCredential(kind: .apiKey, secret: "preview", account: "ada@example.com")) }
        let composio = ComposioAPI(store: secrets, transport: { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let toolkits = ((body["params"] as? [String: Any])?["arguments"] as? [String: Any])?["toolkits"] as? [[String: Any]] ?? []
            var results: [String: Any] = [:]
            for slug in toolkits.compactMap({ $0["name"] as? String }) {
                let emails = connected[slug] ?? []
                results[slug] = ["toolkit": slug, "status": emails.isEmpty ? "initiated" : "active",
                                 "accounts": emails.enumerated().map { ["id": "\(slug)_preview\($0.offset)", "status": "active", "user_info": ["email": $0.element]] as [String: Any] }]
            }
            let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
            let result: [String: Any] = ["content": [["type": "text", "text": text]], "isError": false]
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
        Task { await composio.loadCredential(); await composio.refreshApps() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        return composio
    }

    /// A custom server for the previews: it lists two tools, or answers 401 when `fail` is set.
    private static func previewServer(fail: Bool) -> MCPHTTPClient.Transport {
        { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            if fail || request.url?.host == "wiki.example.com" { return MCPHTTPResponse(data: Data(#"{"error":"unauthorized"}"#.utf8), status: 401) }
            guard let id = body["id"] else { return MCPHTTPResponse(data: Data(), status: 202) }
            var result: [String: Any] = [:]
            switch body["method"] as? String {
            case "initialize": result = ["protocolVersion": "2025-03-26", "capabilities": [:], "serverInfo": ["name": "preview", "version": "1"]]
            case "tools/list":
                result = ["tools": [["name": "search_docs", "description": "Search the team's documents"],
                                    ["name": "read_page", "description": "Read one page by its id"]]]
            default: break
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])) ?? Data()
            return MCPHTTPResponse(data: data, status: 200)
        }
    }

    /// The connections of the previews: Linear connected directly, a server that works, one that cannot be reached and a local command.
    private static func connectionsPreview(composio: ComposioAPI) -> ConnectionsAPI {
        let linear = ComposioCatalog.shared.entry("linear")
        let list = [
            Connection(id: "linear", app: "linear", name: "Linear", route: .direct, url: linear?.url, auth: .oauth),
            Connection(id: "docs", name: "Team docs", route: .custom, url: URL(string: "https://mcp.example.com/docs"), auth: .token),
            Connection(id: "wiki", name: "Wiki", route: .custom, url: URL(string: "https://wiki.example.com/mcp"), auth: .header, headerName: "X-Api-Key"),
            Connection(id: "notes", name: "Local notes", route: .custom, command: "npx", arguments: ["-y", "@example/notes-mcp"], auth: .none, enabled: false),
        ]
        let store = ConnectionStore()
        store.save(list)
        let api = ConnectionsAPI(store: store, secrets: ConnectionSecrets(store: InMemorySecretStore()), transport: previewServer(fail: false), composio: composio)
        return api
    }

    private static func flowPreview(composio: ComposioAPI, connections: ConnectionsAPI) -> ConnectFlow {
        ConnectFlow(composio: composio, connections: connections, browser: { BrowserSignIn.browser() }, open: { _ in })
    }

    /// Settings > Connect apps: the catalogue signed out and signed in, the Composio step, the connected list with the Composio account row,
    /// the sign out confirmation, and the custom server sheet. Each page is drawn at the Settings page width.
    private static func renderConnections(to dir: URL) {
        let connected = composioPreview(connected: ["gmail": ["ada@example.com"], "slack": ["ada@example.com", "ada@work.example.com"], "github": ["ada@example.com"]])
        let signedOut = composioPreview(signedIn: false)
        let withConnections = connectionsPreview(composio: connected)
        let noConnections = ConnectionsAPI(secrets: ConnectionSecrets(store: InMemorySecretStore()), composio: signedOut)
        let connectedFlow = flowPreview(composio: connected, connections: withConnections)
        let signedOutFlow = flowPreview(composio: signedOut, connections: noConnections)
        let stepFlow = flowPreview(composio: signedOut, connections: noConnections)
        Task { await stepFlow.start("gmail") }
        // A server that answers, one that refuses, and a local command that is waiting for the user's agreement.
        let working = CustomServerForm(connections: ConnectionsAPI(secrets: ConnectionSecrets(store: InMemorySecretStore()), transport: previewServer(fail: false),
                                                                   composio: signedOut), browser: { BrowserSignIn.browser() })
        working.name = "Team docs"; working.auth = .token; working.address = "https://mcp.example.com/docs"; working.token = "preview-token"
        let refused = CustomServerForm(connections: ConnectionsAPI(secrets: ConnectionSecrets(store: InMemorySecretStore()), transport: previewServer(fail: true),
                                                                   composio: signedOut), browser: { BrowserSignIn.browser() })
        refused.name = "Wiki"; refused.auth = .header; refused.address = "https://wiki.example.com/mcp"; refused.headerName = "X-Api-Key"; refused.headerValue = "preview"
        let command = CustomServerForm(connections: noConnections, browser: { BrowserSignIn.browser() })
        command.name = "Local notes"; command.kind = .command; command.command = "npx"; command.arguments = "-y @example/notes-mcp --folder \"My Notes\""
        command.environment = [.init(name: "NOTES_TOKEN", value: "preview")]
        var problems: [String: String] = [:]
        // This Mac: Calendar connected, and Reminders refused by macOS. A fake store and a fake probe, so nothing asks macOS or reads a calendar.
        let thisMacState = DeviceAppsStore()
        thisMacState.setConnected(.calendar, true)
        let thisMac = DeviceAppsAPI(state: thisMacState, device: SampleDeviceStore(),
                                    permissions: PermissionsAPI(probe: SamplePermissionProbe(calendars: .granted), opener: UnsupportedURLOpener(), appInfo: UnsupportedAppInfo()))
        Task { await working.test(); await refused.test(); problems = await withConnections.problems(); await thisMac.refresh() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let searchQuery = "basecamp"
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            func page(_ composio: ComposioAPI, _ connections: ConnectionsAPI, _ flow: ConnectFlow, query: String = "", category: String? = nil,
                      showConnected: Bool = false, confirmingSignOut: Bool = false, problems: [String: String] = [:]) -> some View {
                ConnectionsBody(composio: composio, connections: connections, flow: flow, deviceApps: thisMac, query: query, category: category, showConnected: showConnected,
                                confirmingSignOut: confirmingSignOut, problems: problems)
                    .formStyle(.grouped).frame(width: 540, height: 900)
            }
            render(page(signedOut, noConnections, signedOutFlow), to: dir, "connections-signed-out-\(suffix)", scheme: scheme)
            render(page(connected, withConnections, connectedFlow, category: "Docs and files"), to: dir, "connections-category-\(suffix)", scheme: scheme)
            render(page(signedOut, noConnections, signedOutFlow, query: searchQuery), to: dir, "connections-search-\(suffix)", scheme: scheme)
            render(ConnectStepView(flow: stepFlow).background(Color(nsColor: .windowBackgroundColor)), to: dir, "connections-composio-step-\(suffix)", scheme: scheme)
            render(page(connected, withConnections, connectedFlow, showConnected: true, problems: problems), to: dir, "connections-connected-list-\(suffix)", scheme: scheme)
            render(page(connected, withConnections, connectedFlow, showConnected: true, confirmingSignOut: true, problems: problems), to: dir,
                   "connections-sign-out-\(suffix)", scheme: scheme)
            render(CustomServerSheet(form: working) {}, to: dir, "connections-custom-tools-\(suffix)", scheme: scheme)
            render(CustomServerSheet(form: refused) {}, to: dir, "connections-custom-error-\(suffix)", scheme: scheme)
            render(CustomServerSheet(form: command, asking: true) {}, to: dir, "connections-custom-command-\(suffix)", scheme: scheme)
        }
    }

    /// The Apps step signed out, and signed in with Gmail and Google Calendar connected.
    private static func renderOnboardingApps(to dir: URL, store: OnboardingStore) {
        let signedOut = ComposioAPI(store: .unsupported, transport: { _ in (Data(), 404) })
        let secrets = ComposioCredentialStore(store: InMemorySecretStore())
        secrets.save(ComposioCredential(kind: .apiKey, secret: "preview"))
        let signedIn = ComposioAPI(store: secrets, transport: { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let toolkits = (((body["params"] as? [String: Any])?["arguments"] as? [String: Any])?["toolkits"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            var results: [String: Any] = [:]
            for slug in toolkits {
                let on = ["gmail", "googlecalendar"].contains(slug)
                results[slug] = ["toolkit": slug, "status": on ? "active" : "initiated", "accounts": on ? [["id": "\(slug)_preview", "status": "active"]] : []]
            }
            let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["data": ["results": results]])) ?? Data(), as: UTF8.self)
            let result: [String: Any] = ["content": [["type": "text", "text": text]], "isError": false]
            return ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200)
        })
        Task { await signedIn.loadCredential(); await signedIn.refreshApps() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        var flow = OnboardingFlow(steps: OnboardingStep.allCases)
        flow.next(); flow.next()
        for (name, composio) in [("signed-out", signedOut), ("signed-in", signedIn)] {
            let pet = PetStepModel(creation: PetCreation(creator: PendingPetCreator()) { _ in "" }, entries: PetLibrary.entries(bundled: PetLibrary.bundledFolder, library: PetLibrary.folder, current: nil))
            let model = OnboardingModel(flow: flow, store: store, agent: OnboardingAgentModel(), pet: pet, composio: composio, openSettings: { _ in })
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                render(OnboardingView(model: model), to: dir, "onboarding-apps-\(name)-\(suffix)", scheme: scheme)
            }
        }
    }

    /// The capsule above the input in each state with queued messages beside it, the popover with six kinds of work, and the sheet on the phone.
    private static func renderBackgroundWork(to dir: URL) {
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(ChatView(session: chatModel(backgroundSession(queued: false, work: false))).frame(width: 520, height: 640).panel(), to: dir,
                   "chat-background-idle" + suffix, scheme: scheme)
            render(ChatView(session: chatModel(backgroundSession(queued: true, work: true))).frame(width: 520, height: 640).panel(), to: dir,
                   "chat-background-queued" + suffix, scheme: scheme)
            let list = BackgroundPopover(session: chatModel(backgroundSession(queued: false, work: true)), expanded: ["agent-1"])
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
                .background { ChatBackdrop() }
            render(list, to: dir, "background-list" + suffix, scheme: scheme)
        }
    }

    /// A dashboard open in the window and the approval sheet, from made-up data. ironpet ships no dashboards: these exist only here.
    private static func renderDashboards(to dir: URL, chat: ChatSession, sessions: SessionStore, signals: SignalStore, tasks: TasksAPI,
                                         meetings: MeetingsAPI, settings: SettingsModel) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-dashboards-\(UUID().uuidString)")
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: folder), watch: false))
        guard (try? api.create(CreateDashboardRequest(id: "work", title: "Work", icon: "briefcase", color: "teal", count: true, script: sampleDashboardScript))) != nil else { return }
        _ = try? api.create(CreateDashboardRequest(id: "release", title: "Release", icon: "shippingbox", color: "orange", script: "export default { view() { return Column([]); } };"))
        let work = sampleDashboardApproval
        // A Markdown node, drawn by the chat renderer.
        let notes = DashboardNode(type: "column", children: [DashboardNode(type: "markdown", text: "# Notes\n- one\n- two\n\n`code`\n\n[site](https://ironpet.ai)")])
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let view = DashboardNodeView(node: notes, onAction: { _ in })
                .environment(\.dashboardMarkdown) { AnyView(MarkdownView(text: $0)) }
                .padding(16).frame(width: 420, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            render(view, to: dir, "dashboard-markdown-\(suffix)", scheme: scheme)
        }
        // An image from the dashboard's folder, one that shows only its alt text, and a progress bar of each kind. An offscreen render
        // cannot load an address, so the address case is the alt text the node falls back to.
        let media = DashboardNode(type: "column", children: [
            DashboardNode(type: "text", text: "Release 4.2", style: "heading"),
            DashboardNode(type: "progress", text: "Upload", fraction: 0.4),
            DashboardNode(type: "progress", text: "Waiting for the build"),
            DashboardNode(type: "image", text: "Build graph", path: "graph.png"),
            DashboardNode(type: "image", text: "Avatar of the author (host not approved)"),
        ])
        let sample = NSImage(size: NSSize(width: 360, height: 120), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill()
            NSColor.white.withAlphaComponent(0.8).setFill()
            for index in 0..<8 { NSRect(x: 16 + CGFloat(index) * 42, y: 12, width: 28, height: 20 + CGFloat(index * 11)).fill() }
            return true
        }
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let view = DashboardNodeView(node: media, onAction: { _ in })
                .environment(\.dashboardLocalImage) { _ in Image(nsImage: sample) }
                .padding(16).frame(width: 420, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            render(view, to: dir, "dashboard-media-\(suffix)", scheme: scheme)
        }
        // The form controls: a toggle, a segmented and a menu picker, a date, a stepper at its maximum and a slider.
        let controls = DashboardNode(type: "column", children: [
            DashboardNode(type: "text", text: "Tasks", style: "heading"),
            DashboardNode(type: "toggle", label: "Show done", value: "true", action: "h0"),
            DashboardNode(type: "row", children: [
                DashboardNode(type: "text", text: "Notify me", grow: true),
                DashboardNode(type: "toggle", label: "On", value: "true", action: "h6"),
            ]),
            DashboardNode(type: "picker", style: "segmented", label: "Who", value: "Mine", action: "h1", options: ["All", "Mine"]),
            DashboardNode(type: "picker", style: "menu", label: "Sort by", value: "Due date", action: "h2", options: ["Due date", "Title"]),
            DashboardNode(type: "datepicker", label: "Due", value: "2026-12-24", action: "h3"),
            DashboardNode(type: "stepper", label: "Count (max 3)", value: "3", action: "h4", min: 0, max: 3, step: 1),
            DashboardNode(type: "slider", label: "Volume", value: "35", action: "h5", min: 0, max: 100, step: 5),
            DashboardNode(type: "row", children: [
                DashboardNode(type: "button", label: "Plain", action: "b0"),
                DashboardNode(type: "button", label: "Good", tone: "good", symbol: "checkmark", action: "b1"),
                DashboardNode(type: "button", label: "Warn", tone: "warn", action: "b2"),
                DashboardNode(type: "button", label: "Bad", tone: "bad", symbol: "trash", action: "b3"),
                DashboardNode(type: "button", label: "Info", tone: "info", action: "b4"),
            ]),
        ])
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let view = DashboardNodeView(node: controls, onAction: { _ in })
                .padding(16).frame(width: 420, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            render(view, to: dir, "dashboard-controls-\(suffix)", scheme: scheme)
        }
        // A list mixing checked, unchecked, symbol and plain items, at the width of the Mac window and of the iPhone.
        let checks = DashboardNode(type: "column", children: [DashboardNode(type: "list", children: [
            DashboardNode(type: "item", text: "Write the release notes", caption: "Due today", action: "c0", check: DashboardItemCheck(checked: false, action: "k0")),
            DashboardNode(type: "item", text: "Review the pull request", tone: "warn", badge: "2 days", action: "c1", check: DashboardItemCheck(checked: true, action: "k1")),
            DashboardNode(type: "item", text: "Rotate the keys", tone: "info", symbol: "key", check: DashboardItemCheck(checked: false, action: "k2")),
            DashboardNode(type: "item", text: "Done and symbol", symbol: "star", check: DashboardItemCheck(checked: true, action: "k3")),
            DashboardNode(type: "item", text: "An item without a check", caption: "Looks as before"),
        ])])
        for width: CGFloat in [720, 390] {
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                let view = DashboardNodeView(node: checks, onAction: { _ in })
                    .padding(16).frame(width: width, alignment: .leading)
                    .background(Color(nsColor: .windowBackgroundColor))
                render(view, to: dir, "dashboard-list-check-\(Int(width))-\(suffix)", scheme: scheme)
            }
        }
        // A Web node: HTML in a web view, as tall as its content. The web view loads in the background, so the snapshot waits for it.
        let report = DashboardNode(type: "column", children: [DashboardNode(type: "card", text: "Report", children: [DashboardNode(type: "web", html: sampleDashboardHTML)])])
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let view = DashboardNodeView(node: report, onAction: { _ in })
                .padding(16).frame(width: 420, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            guard let rep = snapshot(view, wait: 2.5, scheme: scheme) else { continue }
            let file = dir.appendingPathComponent("dashboard-web-\(suffix).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: file)
            print("wrote \(file.path)")
        }
        // The content of a sheet. An offscreen render cannot present one, so the preview draws what the sheet holds.
        let sheet = DashboardNode(type: "sheet", text: "Edit row", action: "g1h0", children: [
            DashboardNode(type: "text", text: "Beta", style: "heading"),
            DashboardNode(type: "stat", label: "Open", value: "4", tone: "warn"),
            DashboardNode(type: "button", label: "Delete", action: "g1h1"),
            DashboardNode(type: "textfield", placeholder: "Note", submit: "g1h2", lines: 4),
        ] + (1...12).map { DashboardNode(type: "text", text: "Long content line \($0) that makes the sheet scroll.") },
        footer: [DashboardNode(type: "button", label: "Cancel", action: "g1h3"), DashboardNode(type: "button", label: "Send", tone: "good", action: "g1h4")])
        // A plain and a toned button in one row are the same height.
        let buttons = DashboardNode(type: "row", children: [
            DashboardNode(type: "button", label: "Plain", action: "b0"),
            DashboardNode(type: "button", label: "Good", tone: "good", action: "b1"),
        ])
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(DashboardNodeView(node: buttons, onAction: { _ in }).padding(16).background(Color(nsColor: .windowBackgroundColor)),
                   to: dir, "dashboard-buttons-\(suffix)", scheme: scheme)
        }
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(DashboardSheet(node: sheet, scale: 1, onAction: { _ in }).content.background(Color(nsColor: .windowBackgroundColor)),
                   to: dir, "dashboard-sheet-\(suffix)", scheme: scheme)
        }
        let passwordSheet = DashboardNode(type: "sheet", text: "Unlock vault", children: [
            DashboardNode(type: "text", text: "Vault", style: "heading"),
            DashboardNode(type: "text", text: "Type the vault password."),
            DashboardNode(type: "securefield", label: "Unlock", placeholder: "Password", submit: "g1h0"),
        ])
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(DashboardSheet(node: passwordSheet, scale: 1, onAction: { _ in }).content.background(Color(nsColor: .windowBackgroundColor)),
                   to: dir, "dashboard-password-sheet-\(suffix)", scheme: scheme)
        }
        render(DashboardApprovalSheet(dashboard: work, decidedBefore: true, onApprove: {}, onDeny: {}).panel(), to: dir, "dashboard-approval")
        render(DashboardCapabilitiesSheet(dashboard: work, onAskAgain: {}, onClose: {}).panel(), to: dir, "dashboard-capabilities")
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.open(dashboard: "work")
            let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, dashboards: api, chat: Self.chatModel(chat),
                                         meetings: meetings, settings: settings, actions: .none)
            renderWindow(model: model, session: chat, content: view, to: dir, "dashboard-window-\(suffix)", scheme: scheme)
        }
    }

    /// The "Edit dashboard" popup for a sample dashboard, light and dark.
    private static func renderDashboardEdit(to dir: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-dashboard-edit-\(UUID().uuidString)")
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: folder), watch: false))
        let script = "export default function () { return Column([Text(\"Sample\")]); }"
        guard (try? api.create(CreateDashboardRequest(id: "release", title: "Release", icon: "shippingbox", color: "orange", script: script))) != nil,
              let dashboard = api.list().first else { return }
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            render(DashboardEditPopup(dashboards: api, dashboard: dashboard, onClose: {}).background(Color(nsColor: .windowBackgroundColor)),
                   to: dir, "dashboard-edit-\(suffix)", scheme: scheme)
        }
    }

    /// Tabs (both options), More (collapsed and expanded), Range, and a scrolling Row wider than the window, light and dark, sample data.
    private static func renderDashboardWidgets(to dir: URL) {
        func text(_ t: String) -> DashboardNode { DashboardNode(type: "text", text: t) }
        let tabs = DashboardNode(type: "tabs", text: "Units", value: "°C", children: [text("Today is 20 °C"), text("Today is 68 °F")], options: ["°C", "°F"])
        let more = DashboardNode(type: "more", children: (1...5).map { text("Row \($0) of the list") }, lines: 3)
        let ranges = DashboardNode(type: "column", children: [
            DashboardNode(type: "range", text: "Today", caption: "Low 8, high 21", tone: "warn", points: [8, 21], min: 0, max: 30),
            DashboardNode(type: "range", text: "Week", points: [2, 27], min: 0, max: 30),
        ])
        let scroll = DashboardNode(type: "row", style: "scroll", children: (1...12).map {
            DashboardNode(type: "stat", label: "Day \($0)", value: "\(10 + $0)°")
        })
        let width: CGFloat = 360
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            func frame<V: View>(_ v: V) -> some View { v.padding(16).frame(width: width, alignment: .leading).background(Color(nsColor: .windowBackgroundColor)) }
            render(frame(DashboardTabsView(node: tabs, scale: 1, onAction: { _ in })), to: dir, "dashboard-tabs-first-\(suffix)", scheme: scheme)
            render(frame(DashboardTabsView(node: tabs, scale: 1, pick: 1, onAction: { _ in })), to: dir, "dashboard-tabs-second-\(suffix)", scheme: scheme)
            render(frame(DashboardMoreView(node: more, scale: 1, onAction: { _ in })), to: dir, "dashboard-more-collapsed-\(suffix)", scheme: scheme)
            render(frame(DashboardMoreView(node: more, scale: 1, expanded: true, onAction: { _ in })), to: dir, "dashboard-more-expanded-\(suffix)", scheme: scheme)
            render(frame(DashboardRangeView(node: ranges.children![0], scale: 1)), to: dir, "dashboard-range-\(suffix)", scheme: scheme)
            render(frame(DashboardNodeView(node: scroll, onAction: { _ in })), to: dir, "dashboard-row-scroll-\(suffix)", scheme: scheme)
        }
        render(DashboardNodeView(node: DashboardNode(type: "column", children: [tabs, more, ranges.children![0]]), scale: 1.4, onAction: { _ in })
            .padding(16).frame(width: 520, alignment: .leading).background(Color(nsColor: .windowBackgroundColor)), to: dir, "dashboard-widgets-large-text", scheme: .dark)
    }

    /// A class dashboard with `canGoBack()` and `back(cx)`, as the page draws it in the list and in the detail state: the header has no
    /// chevron in the list and the Memory page's chevron in the detail. Made-up data.
    private static func renderDashboardBack(to dir: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-dashboard-back-\(UUID().uuidString)")
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: folder), watch: false))
        let script = """
            export default class extends Dashboard {
              init() { this.open = null; }
              canGoBack() { return this.open != null; }
              back(cx) { this.open = null; cx.notify(); }
              render() {
                if (this.open != null) return Column([Heading(this.open), Text("Two sections are still a draft.", { style: "caption" })]);
                return Column([List([
                  { title: "Release notes", caption: "Draft", onClick: (cx) => { this.open = "Release notes"; cx.notify(); } },
                  { title: "Staging certificate", caption: "9 days left", onClick: (cx) => { this.open = "Staging certificate"; cx.notify(); } },
                ])]);
              }
            }
            """
        guard (try? api.create(CreateDashboardRequest(id: "release", title: "Release", icon: "shippingbox", color: "orange", script: script))) != nil else { return }
        func settle(_ seconds: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func page() -> some View {
            DashboardPage(id: "release", dashboards: api, onOpenChat: {}, editing: .constant(nil))
                .frame(width: 640, height: 300).background(Color(nsColor: .windowBackgroundColor))
        }
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            // The first view opens the instance. Both snapshots read the same running instance through the page's own session.
            Task { _ = try? await api.view("release") }
            settle()
            render(page(), to: dir, "dashboard-back-list-\(suffix)", scheme: scheme)
            Task {
                guard let view = try? await api.view("release"), let handler = Self.firstAction(in: view.root) else { return }
                _ = try? await api.click(DashboardClickRequest(id: "release", handler: handler))
            }
            settle()
            render(page(), to: dir, "dashboard-back-detail-\(suffix)", scheme: scheme)
            Task { _ = try? await api.back("release") }
            settle()
        }
        api.close("release")
    }

    /// A bar chart with its third bar hovered and that bar's tooltip, light and dark. Drawn with `ImageRenderer`, so no window opens. The
    /// tooltip sits where the Mac puts it, below and right of the pointer.
    private static func renderDashboardTooltips(to dir: URL) {
        let tip = DashboardNode(type: "column", children: [
            DashboardNode(type: "row", children: [
                DashboardNode(type: "image", tone: "info", symbol: "dollarsign.circle"),
                DashboardNode(type: "text", text: "$629", tone: "good"),
            ]),
            DashboardNode(type: "text", text: "Wed 16 Dec, 3 runs", style: "caption"),
        ])
        let points: [Double] = [412, 380, 629, 301, 455]
        let days = ["Mon", "Tue", "Wed", "Thu", "Fri"]
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let view = ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Cost per day").font(.system(size: 12, weight: .semibold))
                    DashboardChartPlot(points: points, bars: true, highlight: 2)
                        .frame(height: 90)
                        .foregroundStyle(DashboardColors.tone("info"))
                    HStack { ForEach(days, id: \.self) { Text($0).font(.system(size: 10)).foregroundStyle(.secondary).frame(maxWidth: .infinity) } }
                }
                .padding(12)
                .frame(width: 320, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
                DashboardTooltipContent(node: tip, onAction: { _ in })
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                    .fixedSize()
                    .offset(x: 170, y: 90)
            }
            .padding(16).frame(width: 360, height: 220, alignment: .topLeading)
            .background(SharedTheme.window)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { continue }
            let file = dir.appendingPathComponent("dashboard-tooltips-\(suffix).png")
            try? png.write(to: file)
            print("wrote \(file.path)")
        }
    }

    /// The Inbox and Alerts examples from `web/content/docs/dashboards.md` (read from the working directory, so run it from the repo root),
    /// on made-up inbox items and alerts: the list, then the detail page after a tap on the first item. Nothing is written outside a
    /// temporary folder.
    private static func renderDashboardExamples(to dir: URL) {
        guard let page = try? String(contentsOfFile: "web/content/docs/dashboards.md", encoding: .utf8) else { return }
        func block(_ heading: String, _ language: String) -> String? {
            guard let section = page.components(separatedBy: "### \(heading)\n").dropFirst().first,
                  let code = section.components(separatedBy: "```\(language)\n").dropFirst().first else { return nil }
            return code.components(separatedBy: "\n```").first
        }
        let items: [[String: Any]] = [
            ["id": "i1", "title": "Reply to the landlord", "notes": "Ask about **the lease**.\n\n- sign the new term\n- scan the pages", "created": "2026-12-01T09:00:00Z",
             "due": "2026-12-20", "source": "Weekly review"],
            ["id": "i2", "title": "Fix the flaky login test", "notes": "", "created": "2026-12-02T09:00:00Z", "source": "Standup", "url": "https://example.com/pr/7"],
            ["id": "i3", "title": "Book flights for the offsite", "notes": "Quote from Sam: cheapest on the 14th.", "created": "2026-12-03T09:00:00Z", "source": "Standup"],
        ]
        let alerts: [[String: Any]] = [
            ["id": "a1", "title": "CI failed on main", "subtitle": "ironpet build 4812", "label": "CI", "created": "2026-12-10T08:30:00Z", "url": "https://example.com/ci/4812"],
            ["id": "a2", "title": "Review requested", "subtitle": "ironpet#901 from Sam", "label": "Review", "created": "2026-12-10T09:30:00Z"],
            ["id": "a3", "title": "Deploy finished", "subtitle": "staging, 4 minutes", "label": "Deploy", "created": "2026-12-10T10:30:00Z"],
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-dashboard-examples-\(UUID().uuidString)")
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: folder), watch: false),
                                sources: .init(inbox: { items }, alerts: { alerts }))
        let examples = [("inbox", "Example: Inbox", "Inbox", "tray", "blue", DashboardCapabilities(read: ["inbox"], write: ["inbox"])),
                        ("alerts", "Example: Alerts", "Alerts", "bell", "orange", DashboardCapabilities(read: ["alerts"], write: ["alerts"]))]
        for (id, heading, title, icon, color, capabilities) in examples {
            guard let script = block(heading, "js"),
                  (try? api.create(CreateDashboardRequest(id: id, title: title, icon: icon, color: color, capabilities: capabilities, script: script))) != nil else { return }
            try? api.store.approve(id)
        }
        func settle(_ seconds: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        for (id, _, _, _, _, _) in examples {
            func page() -> some View {
                DashboardPage(id: id, dashboards: api, onOpenChat: {}, editing: .constant(nil))
                    .frame(width: 640, height: 420).background(Color(nsColor: .windowBackgroundColor))
            }
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                Task { _ = try? await api.view(id) }
                settle()
                render(page(), to: dir, "dashboard-example-\(id)-list-\(suffix)", scheme: scheme)
                Task {
                    guard let view = try? await api.view(id), let handler = Self.firstItemAction(in: view.root) else { return }
                    _ = try? await api.click(DashboardClickRequest(id: id, handler: handler))
                }
                settle()
                render(page(), to: dir, "dashboard-example-\(id)-detail-\(suffix)", scheme: scheme)
                Task { _ = try? await api.back(id) }
                settle()
            }
            api.close(id)
        }
    }

    /// The handler of the first list item, which opens its detail page.
    private static func firstItemAction(in node: DashboardNode?) -> String? {
        guard let node else { return nil }
        if node.type == "item", let action = node.action { return action }
        return node.children?.lazy.compactMap { firstItemAction(in: $0) }.first
    }

    private static func firstAction(in node: DashboardNode?) -> String? {
        guard let node else { return nil }
        if let action = node.action { return action }
        return node.children?.lazy.compactMap { firstAction(in: $0) }.first
    }

    /// The Work dashboard: counts, the agents that need you, a chart and a button. ironpet ships no dashboards: it exists only here.
    static let sampleDashboardScript = """
            export default {
              view() {
                return Column([
                  Text("Work", { style: "title" }),
                  Row([
                    Stat({ label: "Waiting for you", value: "2", caption: "agents", tone: "warn" }),
                    Stat({ label: "Working", value: "3", caption: "agents", tone: "info" }),
                    Stat({ label: "Failed CI", value: "1", caption: "pull requests", tone: "bad" }),
                  ]),
                  Search({ placeholder: "Filter pull requests" }),
                  Card({ title: "Needs you", badge: "2", tone: "warn", children: [
                    List([
                      { title: "Fix the flaky login test", caption: "Claude Code in ironpet", badge: "Input", tone: "warn", symbol: "circle.fill", actions: [
                        { label: "Done", tone: "good", symbol: "checkmark", onClick: () => ironpet.openChat() },
                        { label: "Delete", tone: "bad", symbol: "trash", onClick: () => ironpet.openChat() },
                      ] },
                      { title: "Review the sidebar order", caption: "Cursor in ironpet-ios", badge: "Approve", tone: "warn", symbol: "circle.fill" },
                    ]),
                  ] }),
                  Card({ title: "Pull requests", children: [
                    Row([Button({ label: "#145", onClick: () => ironpet.openChat() }), Button({ label: "PR #146", onClick: () => ironpet.openChat() })]),
                    Row([Text("Review queue"), Spacer(), Button({ label: "Open", onClick: () => ironpet.openChat() })]),
                    Row([Text("Fills the rest", { grow: true }), Button({ label: "Go", onClick: () => ironpet.openChat() })]),
                  ] }),
                  Chart({ title: "Finished agents this week", kind: "bar", points: [3, 5, 2, 6, 4, 7, 5], labels: ["M", "T", "W", "T", "F", "S", "S"] }),
                  Button({ label: "Ask Ghost what to do first", symbol: "sparkles", onClick: () => ironpet.openChat() }),
                ]);
              },
              count() { return 2; },
            };
            """

    /// What the approval sheet lists for the Work dashboard.
    static let sampleDashboardApproval = RemoteDashboard(id: "work", title: "Work", icon: "briefcase", color: "teal", showsCount: true, count: 2, approval: "pending", capabilities: [
            RemoteDashboardCapability(kind: "read", title: "Read agents and the inbox", detail: "Sees the titles of your agent sessions and inbox items."),
            RemoteDashboardCapability(kind: "run", title: "Run gh pr list", detail: "Runs this command as you, without a shell.", isNew: true),
            RemoteDashboardCapability(kind: "prompt", title: "Send Ghost a message", detail: "A button can start a chat turn for you."),
        ])

    /// The Usage tab with a week of made-up events: cost mode, requests mode and the hourly Today range.
    /// Two agents on one Mac: their two pets side by side, the window with a row for each pet, and Settings → Pets.
    private static func renderSeveralAgents(to dir: URL, spriteA: String?, spriteB: String?) {
        guard let database = try? Database(path: nil, migrations: AppMigrations.all) else { return }
        let registry = AgentRegistry(database: database)
        guard let bunny = try? registry.create(name: "Bunny", pet: spriteB, agentCli: "claude", model: "opus", instructions: "Keep answers short."),
              let cat = try? registry.create(name: "Cat", agentCli: "codex") else { return }
        _ = try? registry.update(cat.id, AgentRecordPatch(enabled: false))
        let records = AgentRecordsAPI(registry: registry)

        func pet(_ name: String, sprite: String?, row: AtlasRow) -> some View {
            VStack(spacing: 4) {
                PetScene(atlas: Atlas.loadDefault(sprite: sprite), row: row, frame: 0, bubbles: [], solid: true)
                Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        render(HStack(alignment: .bottom, spacing: -40) {
            pet("Ghost", sprite: spriteA, row: .running)
            pet("Bunny", sprite: spriteB, row: .waiting)
        }.padding(20).background(Color(white: 0.1)), to: dir, "agents-two-pets")

        // One window with a row for each pet: Bunny's chat is open, Ghost is working and a third pet waits for an answer.
        let session = ChatSession(restore: false, agentID: bunny.id)
        session.loadPreview(.done)
        let model = chatModel(session)
        model.agentName = "Bunny"
        model.avatar = AvatarSprite(path: spriteB)
        let ghostModel = chatModel(ChatSession(restore: false))
        let fox = chatModel(ChatSession(restore: false, agentID: "agent_fox"))
        fox.agentName = "Fox"
        let sessions = SessionStore()
        let signals = SignalStore()
        for (name, collapsed) in [("window-pets-sidebar", false), ("window-pets-rail", true)] {
            let window = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            window.sidebarCollapsed = collapsed
            window.setPets([WindowPet(agentID: AgentOwner.defaultID, name: nil, avatar: nil, model: ghostModel, mood: .working),
                            WindowPet(agentID: bunny.id, name: "Bunny", avatar: AvatarSprite(path: spriteB), model: model, mood: nil),
                            WindowPet(agentID: "agent_fox", name: "Fox", avatar: AvatarSprite(path: spriteA), model: fox, mood: .needsInput)])
            window.open(pet: bunny.id)
            let view = IronPetWindowView(model: window, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: sampleTasks(),
                                         chat: ghostModel, actions: .none)
            render(view.frame(width: 780, height: 560).panel(), to: dir, name)
        }

        let gallery = PetGalleryModel(sprite: { spriteB })
        render(Form { PetsSection(api: records, gallery: gallery, buildPet: { _ in }) }.formStyle(.grouped).frame(width: 540, height: 360).panel(), to: dir, "settings-pets")
        // The gallery decodes the sheets off the main thread, so let it finish before the picture is taken.
        gallery.setWindowShown(true)
        gallery.setViewShown(true)
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        render(PetDetails(api: records, gallery: gallery, petID: bunny.id, buildPet: { _ in }, close: {}).panel(), to: dir, "settings-pet-details")
        gallery.setViewShown(false)
    }

    private static func renderUsage(to dir: URL) {
        guard let database = try? Database(path: nil, migrations: AppMigrations.all) else { return }
        let store = UsageStore(database: database)
        let calendar = Calendar.current
        let now = Date()
        let start = calendar.startOfDay(for: now)
        let features: [(UsageFeature, String, Double)] = [(.chat, "claude-opus", 0.9), (.automations, "claude-sonnet", 0.2),
                                                            (.meetingSummary, "claude-sonnet", 0.35)]
        for back in 0..<7 {
            for (index, item) in features.enumerated() {
                guard let day = calendar.date(byAdding: .day, value: -back, to: start) else { continue }
                for turn in 0...(index + back % 3) {
                    let at = min(now, day.addingTimeInterval(Double(8 + index * 3 + turn) * 3600))
                    store.record(UsageEvent(at: at, feature: item.0, model: item.1, duration: 20, inputTokens: 4000, outputTokens: 600,
                                            cost: item.2 * Double(1 + (back + turn) % 3), currency: "USD"))
                }
            }
        }
        // One day with every feature, so the tooltip is rendered at its tallest.
        for (index, feature) in UsageFeature.allCases.enumerated() where !features.contains(where: { $0.0 == feature }) && feature != .voiceTranscription {
            store.record(UsageEvent(at: min(now, start.addingTimeInterval(Double(2 + index) * 3600)), feature: feature, model: "demo-model", duration: 5,
                                    inputTokens: 500, outputTokens: 100, cost: 0.05 * Double(index + 1), currency: "USD"))
        }
        store.record(UsageEvent(at: now.addingTimeInterval(-60), feature: .voiceTranscription, model: "whisper-1", audioSeconds: 12))
        for (name, days, hourly, cost) in [("usage-cost", 7, false, true), ("usage-requests", 30, false, false), ("usage-today", 1, true, true)] {
            let summary = store.summary(days: days, hourly: hourly, now: now, calendar: calendar)
            render(UsageSettings(range: days, sample: summary, showCost: cost).frame(width: 560, height: 700).panel(),
                   to: dir, name)
            // Hovering the newest column (rightmost, so the tooltip flips left) and the oldest (leftmost).
            if !hourly, let newest = summary.days.last?.day, let oldest = summary.days.first?.day {
                for (suffix, hovered) in [("hover-last", newest), ("hover-first", oldest)] {
                    render(UsageSettings(range: days, sample: summary, showCost: cost, hoveredDay: hovered).frame(width: 560, height: 700).panel(),
                           to: dir, "\(name)-\(suffix)")
                }
            }
        }
    }

    /// The Memory section over invented pages (the names of the design mockups): the list, a search, a page, a page reached from it, a
    /// search with no match. The empty state is the `real-memory` render above, which runs with no memory attached.
    private static func renderMemorySection(chat: ChatSession, sessions: SessionStore, signals: SignalStore, tasks: TasksAPI,
                                            meetings: MeetingsAPI, settings: SettingsModel, to dir: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-memory-section-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        EntityMemoryStore.exportDirectory = folder
        let store = EntityMemoryStore(database: Database.open(path: nil, migrations: MemoryIndex.migrations).database)
        let project = ProjectKey(key: "git.northwind.example/lighthouse", name: "Lighthouse", isRepo: true, workspace: URL(fileURLWithPath: "/Users/you/Projects/lighthouse"))
        var clock = Date().addingTimeInterval(-5 * 86_400)
        store.now = { clock }
        func learn(_ days: Double, _ text: String, _ scope: MemoryScope, _ person: String? = nil, _ source: String = "chat:3f2a9c1d") {
            clock = Date().addingTimeInterval(-days * 86_400)
            _ = store.remember(text, scope: scope, person: person, project: project, source: source)
        }
        learn(4, "Works from Lisbon, one hour behind Berlin.", .me)
        learn(4, "Database migrations are one-way: after a build with new migrations is installed, older builds refuse the database.", .project)
        learn(3, "The CI size limit for the app bundle is 64 MB. Size is measured on CI, since local builds come out larger.", .project, nil, "screen")
        learn(2, "Auto-update for the desktop app is tracked in LH-283.", .project, nil, "tasks")
        learn(2, "Owns the Lighthouse repository and reviews every release build.", .people, "Maya Chen", "tasks")
        learn(1, "Asked that whoever picks up a Lighthouse issue assigns it to themselves.", .people, "Maya Chen", "screen")
        learn(1, "Maya is working with the team to track Lighthouse work as issues instead of a board.", .people, "Maya")
        learn(0, "Said overlapping intents caused most of the misclassification.", .people, "Maya Cheng")
        learn(0, "Wrote the retry queue for failed uploads (LH-412).", .people, "Sam Rivera", "meeting:2026-11-23-1005")
        if let lighthouse = store.entities().first(where: { $0.name == "Lighthouse" }), let maya = store.entities().first(where: { $0.name == "Maya Chen" }) {
            store.link(from: maya.id, to: lighthouse.id, type: "works_on", source: "chat:3f2a9c1d")
        }
        if let pinned = store.entities().first(where: { $0.name == "Lighthouse" }).flatMap({ store.claims(of: $0.id).last }) { store.setPinned(pinned.id, true) }
        store.recordUser(.init(name: "Alex Morgan", aliases: ["A. Morgan"], identifiers: ["alex@example.com", "alex@northwind.example"]), source: "screen")
        let saved = MemoryAPI.live
        MemoryAPI.live = MemoryAPI(services: { nil }, pages: { store })
        defer { MemoryAPI.live = saved; MemorySectionModel.shared.showList(); MemorySectionModel.shared.reload() }
        let lighthouse = store.entities().first { $0.name == "Lighthouse" }?.id
        let maya = store.entities().first { $0.name == "Maya Chen" }?.id
        let steps: [(String, (MemorySectionModel) -> Void)] = [
            ("list", { _ in }),
            ("people-search", { $0.select(.people); $0.query = "maya"; $0.applyQuery() }),
            ("project", { m in if let lighthouse { m.open(lighthouse) } }),
            ("person", { m in if let lighthouse, let maya { m.open(lighthouse); m.open(maya) } }),
            ("no-results", { $0.select(.projects); $0.query = "maya"; $0.applyQuery() }),
            ("about-me", { $0.open("me") }),
        ]
        for (name, setup) in steps {
            for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
                let m = MemorySectionModel.shared
                m.filter = .all; m.clearSearch(); m.showList(); m.reload()
                setup(m)
                let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
                model.section = .memory
                let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks,
                                             chat: Self.chatModel(chat), meetings: meetings, settings: settings, actions: .none)
                renderWindow(model: model, session: chat, content: view, to: dir, "memory-\(name)-\(suffix)", scheme: scheme)
            }
        }
    }

    /// A memory folder with a few notes learned over the last days, one of them undone, or an empty one.
    private static func sampleMemory(in folder: URL, filled: Bool) -> MemorySettingsModel {
        EntityMemoryStore.exportDirectory = folder
        let store = EntityMemoryStore(database: Database.open(path: nil, migrations: MemoryIndex.migrations).database)
        let api = MemoryAPI(services: { nil }, pages: { store })
        guard filled else { return MemorySettingsModel(api: api) }
        var clock = Date().addingTimeInterval(-3 * 86_400)
        store.now = { clock }
        let project = ProjectKey(key: "github.com/you/demo-app", name: "demo-app", isRepo: true, workspace: URL(fileURLWithPath: "/Users/you/code/demo-app"))
        let notes: [(String, MemoryScope, String?, String, TimeInterval)] = [
            ("Prefers pnpm over npm.", .me, nil, "chat:3f2a9c1d", 0),
            ("Tests run with `swift test`; e2e needs the installed app.", .project, nil, "chat:3f2a9c1d", 3600),
            ("Leads the payments team and reviews API changes.", .people, "Ana", "meeting:2026-11-17-1000", 86_400),
            ("Writes commit messages in the conventional style.", .me, nil, "chat:8b1e77c0", 2 * 86_400),
            ("Works from Lisbon, one hour behind Helsinki.", .me, nil, "chat:8b1e77c0", 2 * 86_400 + 3000),
            ("Reviews release PRs on Thursdays.", .people, "Bo", "automation:release-watch", 3 * 86_400 - 600),
        ]
        for (text, scope, person, source, offset) in notes {
            clock = Date().addingTimeInterval(-3 * 86_400 + offset)
            _ = store.remember(text, scope: scope, person: person, project: project, source: source)
        }
        clock = Date().addingTimeInterval(-300)
        _ = store.remember("Uses Vim keybindings everywhere.", scope: .me, source: "chat:c41d09aa")
        if let added = store.recentChanges(limit: 1).first { _ = store.undo(added) }
        return MemorySettingsModel(api: api)
    }

    private static func sampleSettings(chat: ChatSession, config: Config) -> SettingsModel {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let paths = AutomationPaths(file: folder.appendingPathComponent("automations.json"),
                                    directory: folder.appendingPathComponent("automations"))
        let store = AutomationStore(paths: paths, defaults: { AutomationMigration.reminderAutomations() + [AutomationDefaults.github(enabled: true)] },
                                    watch: false)
        let telegram = TelegramBridge(
            client: TelegramAPI(token: { nil }), host: ChatAPI(session: chat), tokens: MemoryTokenStore(),
            storage: .init(users: { [] }, add: { _ in }, remove: { _ in }, offset: { 0 }, setOffset: { _ in }))
        let model = SettingsModel(actions: .init(suspendHotKeys: { _ in }, buildPet: { _ in }),
                                  announcer: Announcer(notifier: Notifier()), telegram: telegram)
        let service = AutomationService(store: store, engine: AutomationEngine(env: .init()))
        // Two Macs and a phone, so the list names each host and the Host picker shows who can host.
        let thisMac = "node_0a0a0a0a0a0a0a0a", otherMac = "node_0b0b0b0b0b0b0b0b"
        service.devices = {
            SessionDevices(thisNode: thisMac, thisName: "MacBook Pro", devices: [],
                           peers: [SyncPeerRecord(nodeID: otherMac, name: "agent-test", kind: .mac, direction: .outbound, lastSuccess: Date()),
                                   SyncPeerRecord(nodeID: "node_0c0c0c0c0c0c0c0c", name: "iPhone", kind: .phone, direction: .inbound, lastSuccess: Date())],
                           tokens: [], now: Date())
        }
        // A desktop app paired with this server, so an automation can name the computer its commands run on.
        service.deviceCommands = DeviceCommands(channels: { nil }, devices: {
            [IronPetCore.RemoteDevice(id: "dev-office-pc", name: "Office PC", created: Date(), kind: .windows)]
        })
        let feeder = Automation(id: "work-feeder", name: "Work dashboard feeder", trigger: .init(type: "interval", minutes: 5, clock: "wall"),
                                action: .init(type: "shell", command: "gh pr list --json number,title > ~/work/prs.json"), createdBy: "user", device: "dev-office-pc")
        try? store.replace((store.automations + [feeder]).map { a in var a = a; a.host = a.id == AutomationDefaults.githubID ? otherMac : thisMac; return a }, agent: nil)
        let api = AutomationsAPI(service: service)
        let sample = api.automations.first?.id ?? AutomationDefaults.githubID
        service.log(sample, "failed", "gh: could not reach api.github.com", detail: "gh pr list --author @me\nerror connecting to api.github.com\ncheck your internet connection", duration: 1.25)
        service.log(sample, "fired", "2 pull requests changed", detail: "#4649 Add screen capture: approved\n#4651 Fix the flaky login test: checks passed", duration: 0.8)
        service.log(sample, "baseline", "First look at your pull requests", duration: 0.6)
        model.automations = api
        return model
    }

    /// The Mac chat state over a sample session, built the way the app builds it, from the API's own snapshot.
    @MainActor
    static func chatModel(_ session: ChatSession) -> ChatViewModel {
        ChatViewModel(api: ChatAPI(session: session), voiceAPI: .standalone(settings: .live), events: APIEventBus(), persists: false)
    }

    /// Draws the ironpet window in a real `IronPetPanel` (traffic lights, sidebar selection and the blur of its
    /// materials) and captures that window from the window server. The offscreen `snapshot` cannot: a borderless
    /// window has no title bar, draws the sidebar selection black and does not blur materials.
    /// Falls back to nil when the window server gives no image (no display), and the caller skips the file.
    static func renderWindow(model: IronPetWindowModel, session: ChatSession?, content: some View, to dir: URL,
                             _ name: String, scheme: ColorScheme) {
        let panel = IronPetPanel(model: model, session: session.map { Self.chatModel($0) }, content: content)
        panel.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        panel.setContentSize(CGSize(width: 780, height: 560))
        panel.setFrameOrigin(CGPoint(x: 60, y: 60))
        // An inactive app draws the traffic lights grey.
        NSApp.setActivationPolicy(.regular)
        panel.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        panel.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        defer { panel.orderOut(nil) }
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(panel.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]) else {
            print("no window image for \(name)")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        let file = dir.appendingPathComponent("\(name).png")
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
        print("wrote \(file.path)")
    }

    /// The Time section (today and this week, and the capture-off state), the Reviews list and one review in full, the weekly review
    /// settings with capture on and off, and an inbox item with "Automate this". All from made-up data.
    private static func renderWeeklyReview(to dir: URL, config: Config) {
        let calendar = Calendar.current
        // Thursday 3 December 2026, 15:00, so "this week" has four days in it whatever day the previews are rendered.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 15)) ?? Date()
        let database = Database.open(path: nil, migrations: AppMigrations.all).database
        let ledger = TimeLedger(database: database)
        let day = { (offset: Int, hour: Double) in calendar.startOfDay(for: now).addingTimeInterval(Double(offset) * 86_400 + hour * 3600) }
        var serial = 0
        func span(_ offset: Int, _ hour: Double, _ minutes: Double, _ app: String, _ title: String, url: String? = nil) {
            serial += 1
            ledger.record(ActiveSpan(id: "s\(serial)", start: day(offset, hour), end: day(offset, hour).addingTimeInterval(minutes * 60), app: "app.\(app.lowercased())",
                                     appName: app, title: title, url: url))
        }
        for offset in -3...0 {
            span(offset, 9, 95, "Cursor", "ironpet")
            span(offset, 11, 70, "Safari", "Pull request", url: "https://github.com/acme/checkout-web/pull/412")
            span(offset, 13.5, 40, "Slack", "Team")
            span(offset, 14.5, offset == 0 ? 30 : 60, "Terminal", "claude")
            if offset < 0 { span(offset, 16, 35, "Mail", "Inbox"); span(offset, 17, 25, "Zoom", "Standup") }
        }
        let week = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        var monday = calendar
        monday.firstWeekday = 2
        let thisMonday = monday.dateInterval(of: .weekOfYear, for: now)?.start ?? week
        _ = thisMonday
        let routines = [
            ReviewRoutine(key: "review-prs", title: "Reviewing pull requests across three projects", minutes: 370,
                          evidence: ["Tuesday: 48 minutes on PR #412, switching between the diff, the ticket and a team thread 31 times",
                                     "23 PRs opened in the browser across checkout-web, mobile-app and infra"],
                          why: "The ticket, the diff, CI and the discussion live in four places, and you come back to check CI by hand.",
                          improvement: "A review queue that lists open review requests with ticket summary, CI state and new comments. Saves about 2 h a week (estimate).",
                          suggestionID: nil),
            ReviewRoutine(key: "agent-polling", title: "Checking on coding agents", minutes: 270,
                          evidence: ["The agent list was opened 62 times, 41 of them when nothing had changed",
                                     "Three agents waited on you for more than an hour (Wednesday 10:12, Thursday 14:40, Friday 09:05)"],
                          why: "You poll for progress instead of being told when an agent needs you.",
                          improvement: "An automation that tells you only when an agent finishes, fails or asks something. Saves about 1.5 h a week (estimate)."),
        ]
        let reviews = [
            WeeklyReviewRecord(id: "2026-11-23", weekStart: day(-10, 0), postedAt: day(-6, 16), activeMinutes: 31 * 60 + 40, previousMinutes: 29 * 60 + 10,
                               report: "**Your week, 23 to 27 November**\n\n31 h 40 m active (last week 29 h 10 m). Code review and CI 9 h 15 m, chatting with agents 7 h 50 m, mail and chat 5 h 30 m.\n\n**1. Reviewing pull requests across three projects: 6 h 10 m**\nSeen: 23 PRs opened in the browser. On Tuesday you spent 48 minutes on PR #412.\nTry: a review queue dashboard. *Saves about 2 h a week (estimate).*\n\n**2. Checking on coding agents: 4 h 30 m**\nSeen: you opened the agent list 62 times, 41 of them when nothing had changed.\nTry: an automation that tells you when an agent needs you.\n\nTwo suggestions are in your inbox with \"Automate this\".",
                               routines: routines),
            WeeklyReviewRecord(id: "2026-11-16", weekStart: day(-17, 0), postedAt: day(-13, 16), activeMinutes: 29 * 60 + 10, previousMinutes: nil,
                               report: "**Your week, 16 to 20 November**\n\n29 h 10 m active.", routines: [routines[0]]),
        ]
        func api(captureOn: Bool, reviews: [WeeklyReviewRecord]) -> ReviewAPI {
            let review = ReviewAPI()
            review.ledger = ledger
            review.now = { now }
            review.captureEnabled = { captureOn }
            review.loadReviews = { reviews }
            return review
        }
        // The inbox: two items from the weekly review beside one from a watcher.
        let store = TaskStore(database: database, now: { now })
        store.suggest([TaskSuggestion.Draft(key: "routine:review-prs", title: "Reviewing pull requests across three projects: 6 h 10 m",
                                            notes: "Seen: Tuesday, 48 minutes on PR #412, switching 31 times between the diff, the ticket and a team thread.\n\nTry: a review queue dashboard with CI state. Saves about 2 h a week (estimate)."),
                       TaskSuggestion.Draft(key: "routine:agent-polling", title: "Checking on coding agents: 4 h 30 m",
                                            notes: "Seen: the agent list opened 62 times, 41 with nothing changed.\n\nTry: an automation that tells you when an agent needs you.")],
                      automation: ReviewAPI.automationID, name: "Weekly review")
        store.suggest([TaskSuggestion.Draft(key: "msg-1", title: "Reply to Sam about the Q4 budget")], automation: "gmail-watch", name: "Gmail")
        let tasks = TasksAPI(store: store)

        let sessions = SessionStore()
        sessions.loadPreview(sampleSessions)
        let signals = SignalStore()
        let chat = ChatSession(restore: false)
        chat.loadPreview(.done)
        func window(_ review: ReviewAPI, section: IronPetSection, page: TimeFormat.Page = .time, open: String? = nil) -> (IronPetWindowModel, IronPetWindowView) {
            let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-previews") ?? .standard)
            model.timeShown = true
            model.section = section
            model.timePage = page
            model.timeReview = open
            let view = IronPetWindowView(model: model, agents: AgentsAPI(store: sessions), alerts: AlertsAPI(store: signals), tasks: tasks, chat: Self.chatModel(chat),
                                         review: review, actions: .none)
            return (model, view)
        }
        var on = config
        on.screenCapture.enabled = true
        var off = config
        off.screenCapture.enabled = false
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            ConfigStore.shared.usePreview(on)
            let live = api(captureOn: true, reviews: reviews)
            for (name, section, page, open) in [("time", IronPetSection.time, TimeFormat.Page.time, String?.none), ("time-reviews", .time, .reviews, nil),
                                                ("time-review-detail", .time, .reviews, "2026-11-23"), ("inbox", .inbox, .time, nil)] {
                let (model, view) = window(live, section: section, page: page, open: open)
                renderWindow(model: model, session: chat, content: view, to: dir, "real-weekly-\(name)-\(suffix)", scheme: scheme)
            }
            ConfigStore.shared.usePreview(off)
            let (model, view) = window(api(captureOn: false, reviews: []), section: .time)
            renderWindow(model: model, session: chat, content: view, to: dir, "real-weekly-time-off-\(suffix)", scheme: scheme)
            let (emptyModel, emptyView) = window(api(captureOn: true, reviews: []), section: .time, page: .reviews)
            ConfigStore.shared.usePreview(on)
            renderWindow(model: emptyModel, session: chat, content: emptyView, to: dir, "real-weekly-reviews-empty-\(suffix)", scheme: scheme)
            for (name, captureConfig) in [("on", on), ("off", off)] {
                ConfigStore.shared.usePreview(captureConfig)
                render(Form { WeeklyReviewSections() }.formStyle(.grouped).frame(width: 560, height: 640).panel(), to: dir,
                       "settings-weekly-review-\(name)-\(suffix)", scheme: scheme)
            }
        }
        ConfigStore.shared.usePreview(config)
    }

    /// Tool call rows in chat: running header, short row, collapsed long command, and expanded single-line and multiline commands.
    private static func renderToolStepRows(to dir: URL) {
        let short = "Ran `npm test`"
        let long = #"Ran `gh issue list --repo irtazahashmi/ironpet --state open --limit 50 --json number,title,assignees | jq -r '.[] | "\(.number)\t\(.title)"'`"#
        let multiline = """
            Ran `for n in 1150 1148 1145; do
              gh issue edit $n --remove-label on-hold >/dev/null && echo "updated $n"
            done`
            """
        let samples: [(ok: Bool?, text: String, expanded: Bool, ranOn: String?)] = [
            (true, short, false, nil),
            (true, long, false, nil),
            (true, long, true, nil),
            (true, multiline, true, "Ran on Mac Studio"),
        ]
        for (suffix, scheme) in [("-dark", ColorScheme.dark), ("-light", .light)] {
            let view = VStack(alignment: .leading, spacing: 14) {
                ChatSystemRow(expanded: false, scale: 1,
                              label: Text(ChatMarkdown.inline(ChatToolSteps.singleLine(long))),
                              toggle: {},
                              icon: { ChatToolRunIcon(.running) },
                              detail: { EmptyView() })
                ChatSystemRow(expanded: true, scale: 1,
                              label: Text("Ran 4 commands"),
                              toggle: {},
                              icon: { ChatToolRunIcon(.done) },
                              detail: {
                    ChatStepList(count: samples.count) { index in
                        let sample = samples[index]
                        ChatToolStepRow(
                            ok: sample.ok,
                            preview: Text(ChatToolSteps.inline(ChatToolSteps.singleLine(sample.text))),
                            full: Text(ChatToolSteps.inline(sample.text)),
                            hasNewlines: sample.text.contains(where: \.isNewline),
                            ranOn: sample.ranOn,
                            scale: 1,
                            initialExpanded: sample.expanded
                        )
                    }
                })
            }
            .padding(16)
            .frame(width: 440, alignment: .leading)
            .panel()
            render(view, to: dir, "chat-tool-steps" + suffix, scheme: scheme)
        }
    }

    /// A chat with two widgets under the agent's replies, in both appearances and at the largest chat text size. Made-up data.
    private static func renderChatWidgets(to dir: URL) {
        for (suffix, scheme, scale) in [("dark", ColorScheme.dark, 1.0), ("light", .light, 1.0), ("large-dark", .dark, 1.3), ("large-light", .light, 1.3)] {
            let session = ChatSession(restore: false)
            session.items = ChatWidgetSamples.conversation()
            render(ChatView(session: chatModel(session)).environment(\.textScale, scale).frame(width: 520, height: 760).panel(), to: dir,
                   "chat-widgets-\(suffix)", scheme: scheme)
        }
    }

    /// The reply hotkey's overlay: the animation on a message field (and the mark without a frame) and a message, in both appearances.
    private static func renderReplyDraft(to dir: URL) {
        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            let backdrop = scheme == .dark ? Color(white: 0.12) : Color(white: 0.94)
            let fieldFill = scheme == .dark ? Color(white: 0.2) : Color.white
            func field<Content: View>(_ text: String, @ViewBuilder _ overlay: () -> Content) -> some View {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fieldFill)
                        .frame(width: 420, height: 56)
                        .overlay(alignment: .leading) { Text(text).font(.system(size: 13)).foregroundStyle(.secondary).padding(.leading, 12) }
                        .padding(ReplyDraftOverlay.outset)
                    overlay()
                }
                .padding(24)
                .background(backdrop)
            }
            let size = CGSize(width: 420 + 2 * ReplyDraftOverlay.outset, height: 56 + 2 * ReplyDraftOverlay.outset)
            render(field("Message Ana") { ReplyProgressView(size: size) }, to: dir, "reply-draft-working-\(suffix)", scheme: scheme)
            render(field("tell him yes but Friday is better") { ReplyProgressView(size: size) }, to: dir, "reply-draft-working-instruction-\(suffix)", scheme: scheme)
            render(field("Message Ana") { ReplyProgressView(size: CGSize(width: ReplyDraftOverlay.markSize, height: ReplyDraftOverlay.markSize), isMark: true) },
                   to: dir, "reply-draft-working-mark-\(suffix)", scheme: scheme)
            render(ReplyMessageView(text: ReplyDraftSkip.secureField.message).padding(24).background(backdrop), to: dir, "reply-draft-message-\(suffix)", scheme: scheme)
        }
    }

    static func snapshot(_ view: some View, wait: TimeInterval = 0.5, scheme: ColorScheme = .dark) -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        let size = host.fittingSize
        window.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(wait))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// Retina snapshots make a GIF several times larger than it needs to be.
    private static func downscale(_ rep: NSBitmapImageRep, width: Int) -> CGImage? {
        guard let image = rep.cgImage else { return nil }
        let height = Int((Double(image.height) * Double(width) / Double(image.width)).rounded())
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func writeGIF(_ frames: [(CGImage, Double)], to file: URL) {
        guard let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, frames.count, nil)
        else { return }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for (image, delay) in frames {
            CGImageDestinationAddImage(dest, image, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay,
            ]] as CFDictionary)
        }
        if CGImageDestinationFinalize(dest) { print("wrote \(file.path) (\(frames.count) frames)") }
    }

    static var sampleSessions: [AgentSession] {
        func session(_ id: String, _ source: AgentSource, _ status: AgentStatus, _ project: String, prompt: String,
                     detail: String? = nil, edited: [String] = [], reply: String? = nil, minutes: Double,
                     iTerm: Bool = false) -> AgentSession {
            var s = AgentSession(id: id, source: source, status: status, prompt: prompt, detail: detail)
            s.origin = SessionOrigin(workspace: "/Users/you/code/\(project)", termProgram: iTerm ? "iTerm.app" : nil,
                                     itermSessionID: iTerm ? "w0t0p0" : nil)
            s.turnStartedAt = Date().addingTimeInterval(-minutes * 60)
            s.updatedAt = s.turnStartedAt
            s.editedFiles = edited
            s.lastResponse = reply
            return s
        }
        return [
            session("1", .claude, .needsInput, "api-server", prompt: "Add rate limiting to the public endpoints",
                    detail: "Run `npm install express-rate-limit`?", minutes: 3, iTerm: true),
            session("2", .cursor, .running, "web-app", prompt: "Make the settings page work on mobile",
                    detail: "Editing SettingsPage.tsx", minutes: 2),
            session("job-k3m9qa", .job, .running, "ironpet", prompt: "Write up last week's merged PRs",
                    detail: "Run gh pr list --state merged", minutes: 4),
            session("3", .claude, .done, "demo-app", prompt: "Why is the login test flaky?",
                    edited: ["a", "b", "c"], reply: "Fixed the flaky login test.", minutes: 6, iTerm: true),
            session("4", .cursor, .failed, "docs-site", prompt: "Upgrade to the new docs theme",
                    reply: "The build fails because the theme needs Node 20.", minutes: 11),
        ]
    }

    /// Agent turns that ended earlier today, as the activity log would list them.
    private static var sampleActivity: [BriefActivity] {
        func turn(_ ref: String, _ kind: BriefActivity.Kind, _ project: String, _ summary: String, minutes: Double) -> BriefActivity {
            BriefActivity(kind: kind, at: Date().addingTimeInterval(-minutes * 60), ref: ref, title: project, detail: summary,
                          agent: "Claude Code", workspace: "/Users/you/code/\(project)", bundleID: nil)
        }
        return [
            turn("claude:a", .sessionDone, "demo-app", "Fixed the flaky login test", minutes: 6),
            turn("claude:b", .sessionDone, "api-server", "Added rate limiting to the public endpoints", minutes: 45),
            turn("cursor:c", .sessionFailed, "docs-site", "The build needs Node 20", minutes: 11),
            BriefActivity(kind: .alertResolved, at: Date().addingTimeInterval(-30 * 60), ref: "5", title: "Fix flaky login test",
                          detail: "CI failed", agent: nil, workspace: nil, bundleID: nil),
        ]
    }

    /// A meeting on the last weekday with open action items, and one from this morning, for the Today previews.
    private static func sampleBriefMeetings() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-brief-meetings")
        try? FileManager.default.removeItem(at: root)
        let calendar = Calendar.current
        let since = BriefBuilder.meetingsSince(weekdays: AutomationDefaults.weekdays, now: Date(), calendar: calendar)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        let meetings = [
            (since.addingTimeInterval(15 * 3600), """
             # Summary

             Planning for the 2.4 release.

             ## Action items
             - [ ] Send the design review notes to the team (owner: Me, due: Friday)
             - [ ] Book the room for the launch review (owner: Me)
             - [x] Share the load test results (owner: Me)
             - [ ] Update the pricing page (owner: Priya)
             """),
            (min(Date().addingTimeInterval(-90 * 60), calendar.startOfDay(for: Date()).addingTimeInterval(10 * 3600)), """
             # Summary

             Weekly sync with the platform team.

             ## Action items
             None.
             """),
        ]
        for (date, summary) in meetings {
            let url = root.appendingPathComponent(formatter.string(from: date))
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? summary.write(to: url.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        return root
    }

    /// Settings → Desktop agent → Triggers with three rules and with none, light and dark.
    private static func renderDesktopTriggers(to dir: URL) {
        func api(_ rules: [DesktopTriggerRule]) -> DesktopAPI {
            let desktop = DesktopAPI(service: DesktopService(DesktopService.Dependencies(privacy: CapturePrivacy())),
                                     settings: SettingsAPI(store: ConfigStore(memory: Config())))
            let store = DesktopTriggerRules(file: nil)
            for rule in rules { _ = store.save(rule) }
            desktop.triggerStore = store
            return desktop
        }
        let rules = [
            DesktopTriggerRule(trigger: .phrase("ship it"), action: .press("Send"), app: "com.apple.mail", appName: "Mail", lasts: .session, sends: true),
            DesktopTriggerRule(trigger: .phrase("save it"), action: .key("cmd+s"), app: "com.apple.Notes", appName: "Notes", lasts: .always, sends: false, enabled: false),
            DesktopTriggerRule(trigger: .phrase("next song"), action: .press("Next"), app: nil, appName: "any app", lasts: .always, sends: false),
        ]
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(Form { DesktopTriggerSettings(desktop: api(rules)) }.formStyle(.grouped).frame(width: 560, height: 250).panel(), to: dir,
                   "settings-desktop-triggers" + suffix, scheme: scheme)
            render(Form { DesktopTriggerSettings(desktop: api([])) }.formStyle(.grouped).frame(width: 560, height: 170).panel(), to: dir,
                   "settings-desktop-triggers-empty" + suffix, scheme: scheme)
        }
    }

    /// The recording bubble: compact, expanded with notes and a waiting chunk, and a note being typed.
    private static func renderMeetingBubble(to dir: URL) {
        let root = sampleMeetings()
        let folder = root.appendingPathComponent("2026-11-16-0930")
        let lines = [
            MeetingLine(track: .them, start: 60, text: "So the refund goes back to the original card.", speaker: "Speaker 2"),
            MeetingLine(track: .them, start: 118, text: "The account credit is removed on the same day.", speaker: "Speaker 2"),
            MeetingLine(track: .them, start: 210, text: "Agreed. And for the refunds already in the queue, how long does it take until the customer sees the money?", speaker: "Speaker 1"),
            MeetingLine(track: .them, start: 227, text: "Three to five days on the card. So the refund goes back to the original card, and the account credit is removed on the same day.", speaker: "Speaker 2"),
        ]
        let controller = MeetingController()
        controller.loadPreviewRecording(folder: folder, appName: "Zoom", lines: lines, waiting: true)
        let library = MeetingLibrary(root: root)
        library.loadNow()
        let api = MeetingsAPI(recorder: controller, library: library)
        let started = MeetingTimeline.secondsOfDay(controller.startedAt ?? Date())
        let stamp = { (elapsed: Int) -> String in
            let t = (started + elapsed) % 86_400
            return String(format: "[%02d:%02d:%02d]", t / 3600, t % 3600 / 60, t % 60)
        }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(MeetingNotes.fileName))
        try? MeetingNotes.save("\(stamp(204)) Ask finance for the double-charge numbers per month", in: folder)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(MeetingView(controller: api, embedded: true).padding(12).frame(width: 300).panel(), to: dir, "meeting-bubble-compact" + suffix, scheme: scheme)
            render(MeetingView(controller: api, embedded: true, expanded: true).padding(12).frame(width: 300).panel(), to: dir,
                   "meeting-bubble-expanded" + suffix, scheme: scheme)
            render(MeetingView(controller: api, embedded: true, draft: "Send the deck to Ana").padding(12).frame(width: 300).panel(), to: dir,
                   "meeting-bubble-typing" + suffix, scheme: scheme)
        }
    }

    /// The recording bubble with and without notes, and a meeting's page with notes.
    private static func renderMeetingNotes(to dir: URL) {
        let root = sampleMeetings()
        let folder = root.appendingPathComponent("2026-11-16-0930")
        let controller = MeetingController()
        controller.loadPreviewRecording(folder: folder, appName: "Zoom")
        let library = MeetingLibrary(root: root)
        library.loadNow()
        let api = MeetingsAPI(recorder: controller, library: library)
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(MeetingNotes.fileName))
            render(MeetingView(controller: api).panel(), to: dir, "meeting-bubble-notes-empty" + suffix, scheme: scheme)
            try? MeetingNotes.save("- ship Friday, not Monday\n- ask Ana about the pricing page\n- Settings stays its own window", in: folder)
            render(MeetingView(controller: api).panel(), to: dir, "meeting-bubble-notes" + suffix, scheme: scheme)
            render(TranscriptsView(meetings: api, focus: .constant("2026-11-16-0930")).frame(width: 640, height: 620).panel(), to: dir,
                   "meeting-page-notes" + suffix, scheme: scheme)
        }
    }

    /// An in-memory list with one task in each state, created at made-up times.
    /// Two made-up meetings in a temporary folder, for the Transcripts section.
    static func sampleMeetings() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-preview-meetings")
        try? FileManager.default.removeItem(at: root)
        let meetings = [
            ("2026-11-16-0930", "# Summary\n\n- **Ship** the one-window layout on Friday; Settings stays its own window.\n",
             "**You:** Shall we keep Settings separate?\n\n**Them:** Yes, it matches what Mac apps do.\n"),
            ("2026-11-13-1400", "# Summary\n\n- Tasks get due dates next; reminders come from Automations.\n",
             "**You:** What is after tasks?\n\n**Them:** Due dates.\n"),
        ]
        for (folder, summary, transcript) in meetings {
            let url = root.appendingPathComponent(folder)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? summary.write(to: url.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
            try? transcript.write(to: url.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        }
        // One second of a made-up tone, so the newest meeting has audio and Regenerate is enabled; the other has none.
        if let first = meetings.first {
            let tone = (0..<WAV.sampleRate).map { Int16($0 / 20 % 2 == 0 ? 6000 : -6000) }
            try? WAV.encode(tone).write(to: root.appendingPathComponent(first.0).appendingPathComponent("mic-001.wav"))
            // The compressed file a device keeps for playback (sync step 7c): a made-up minute and a half of a rising tone.
            let speech: [Int16] = (0..<WAV.sampleRate * 95).map { index in
                let frequency: Double = 180 + Double(index % 16_000) / 80
                let phase: Double = Double(index) * 2 * Double.pi * frequency / 16_000
                return Int16(sin(phase) * 6000)
            }
            let wav = root.appendingPathComponent("preview-audio.wav")
            try? WAV.encode(speech).write(to: wav)
            try? AACMeetingAudio().encode(groups: [[wav]], to: root.appendingPathComponent(first.0).appendingPathComponent(MacMeetingAudio.fileName))
            try? FileManager.default.removeItem(at: wav)
        }
        return root
    }

    /// `yyyy-MM-dd` for a day relative to today, in the local time zone.
    static func isoDay(daysFromNow days: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date())
    }

    static func sampleTasks() -> TasksAPI {
        var clock = Date()
        let store = TaskStore(database: Database.open(path: nil, migrations: AppMigrations.all).database, now: { clock })
        clock = Date().addingTimeInterval(-900)
        store.suggest([("Send the design review notes to the team", "Friday", nil), ("Share the load test results", nil, nil)],
                      meeting: URL(fileURLWithPath: "/Users/you/.ironpet/meetings/2026-11-16-1500"))
        clock = Date().addingTimeInterval(-300)
        store.suggest([TaskSuggestion.Draft(key: "msg-1", title: "Reply to Sam about the Q4 budget", due: nil,
                                            url: URL(string: "https://mail.google.com/mail/u/0/#inbox/1"))],
                      automation: "gmail-watch", name: "Gmail")
        // Items the inbox scan found in a chat and on the screen, one with a link, and one it resolved.
        clock = Date().addingTimeInterval(-360)
        let chatRef = TaskStore.refText(["ref": "chat:sample-thread", "reason": "Found by the inbox scan in a chat between the user and Ghost"]) ?? ""
        store.file(TaskSuggestion.Draft(key: "scan:a", title: "Decide whether to install the new build"), agent: .chat, sourceRef: chatRef)
        clock = Date().addingTimeInterval(-3600)
        store.file(TaskSuggestion.Draft(key: "scan:b", title: "Test the V-Bucks flow, then say ship", notes: "Check the ledger tool returns real data.",
                                        url: URL(string: "https://tickets.example.com/browse/SSP-11797")), agent: .chat, sourceRef: chatRef)
        clock = Date().addingTimeInterval(-540)
        store.file(TaskSuggestion.Draft(key: "scan:c", title: "Write the RFC for moving prompts out of Langfuse",
                                        url: URL(string: "https://docs.example.com/rfc")), agent: .capture,
                   sourceRef: TaskStore.refText(["ref": "capture:1", "reason": "Found by the inbox scan in the text on the user's screen"]) ?? "")
        clock = Date().addingTimeInterval(-9 * 86400)
        store.file(TaskSuggestion.Draft(key: "scan:e", title: "Read the vendor contract before Monday"), agent: .chat, sourceRef: chatRef)
        clock = Date().addingTimeInterval(-30 * 3600)
        store.file(TaskSuggestion.Draft(key: "scan:f", title: "Ask Priya about the staging access"), agent: .chat, sourceRef: chatRef)
        clock = Date().addingTimeInterval(-7200)
        store.file(TaskSuggestion.Draft(key: "scan:d", title: "Answer the permission prompt blocking the agent"), agent: .chat, sourceRef: chatRef)
        // Tasks the user added by hand, and a label on a meeting's item, for the Inbox's label filter and edit form.
        clock = Date().addingTimeInterval(-120)
        _ = try? store.addByHand(title: "Register the car", notes: "Bring the insurance papers.", due: Self.isoDay(daysFromNow: -1), labels: ["car", "errands"])
        if let meetingItem = store.suggestions.first(where: { $0.title.hasPrefix("Share the load test") }) {
            _ = try? store.edit(meetingItem.id, title: meetingItem.title, notes: meetingItem.notes, due: meetingItem.due, labels: ["work"])
        }
        // Due dates in each bucket, and older added dates, for the Inbox's grouping by date.
        for (prefix, days) in [("Reply to Sam", 0), ("Decide whether", 1), ("Write the RFC", 3), ("Test the V-Bucks", 30)] {
            if let item = store.suggestions.first(where: { $0.title.hasPrefix(prefix) }) {
                _ = try? store.edit(item.id, title: item.title, notes: item.notes, due: Self.isoDay(daysFromNow: days), labels: item.labels)
            }
        }
        clock = Date()
        if let done = store.suggestions.first(where: { $0.title.hasPrefix("Answer the permission") }) {
            _ = try? store.resolve(done.id, reason: "The agent got past the prompt: its fix PR merged and closed the issue (checked with gh)", by: "Inbox review")
        }
        return TasksAPI(store: store)
    }

    static var sampleSignals: [Signal] {
        let url = URL(string: "https://github.com/you/web-app/pull/42")!
        return [
            Signal(id: "1", title: "Make the settings page responsive", subtitle: "you/web-app #42 · build", url: url,
                   date: Date().addingTimeInterval(-119.5), label: "CI failed", symbol: "xmark.octagon.fill", mood: .failed, ask: "Why is CI failing?"),
            Signal(id: "2", title: "Add rate limiting to public endpoints", subtitle: "you/api-server #17", url: url,
                   date: Date().addingTimeInterval(-899.5), label: "Review requested", symbol: "eye.fill", mood: .needsInput, ask: "Summarize this PR."),
            Signal(id: "3", title: "Fix flaky login test", subtitle: "you/demo-app #8", url: url,
                   date: Date().addingTimeInterval(-1799.5), label: "Approved", symbol: "hand.thumbsup.fill", mood: .done),
        ].reversed()
    }
}

extension View {
    /// Rounded window look, since the real panels' blur and shadow don't render offscreen.
    func panel() -> some View {
        background { ChatBackdrop() }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .padding(1)
    }
}

/// The pet with its speech bubbles on a plain backdrop, laid out the way they sit on screen.
struct PetScene: View {
    let atlas: Atlas?
    let row: AtlasRow
    let frame: Int
    /// A fixed size keeps the pet in place while bubbles come and go (GIF frames).
    var canvas: CGSize?
    /// A flat backdrop; gradients band badly in a GIF's 256 colours.
    var solid = false
    static let solidBackdrop = Color(red: 0.12, green: 0.14, blue: 0.21)
    static let lightSolidBackdrop = Color(red: 0.945, green: 0.955, blue: 0.973)
    static func solidBackdrop(for scheme: ColorScheme) -> Color {
        scheme == .dark ? solidBackdrop : lightSolidBackdrop
    }
    @Environment(\.colorScheme) private var colorScheme
    private let store = BubbleStore()

    init(atlas: Atlas?, row: AtlasRow, frame: Int, bubbles: [BubbleDraft], canvas: CGSize? = nil, solid: Bool = false) {
        self.atlas = atlas
        self.row = row
        self.frame = frame
        self.canvas = canvas
        self.solid = solid
        bubbles.forEach(store.show)
    }

    @MainActor func fittingSize(for scheme: ColorScheme = .dark) -> CGSize {
        NSHostingView(rootView: self.environment(\.colorScheme, scheme)).fittingSize
    }
    @MainActor var fittingSize: CGSize { fittingSize(for: .dark) }

    var body: some View {
        let size = CGSize(width: Atlas.cell.width * 0.9, height: Atlas.cell.height * 0.9)
        HStack(alignment: .bottom, spacing: -30) {
            BubbleStackView(api: BubblesAPI(store: store), filter: BubbleFilter())
                .padding(.bottom, size.height * 0.62 - BubbleStackView.tailFromBottom)
            Group {
                if let image = atlas?.frame(row, frame) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                } else {
                    Image(systemName: "pawprint.fill").resizable().scaledToFit().padding(40)
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .padding(28)
        .frame(width: canvas?.width, height: canvas?.height, alignment: .bottomTrailing)
        .background {
            if solid {
                Self.solidBackdrop(for: colorScheme)
            } else if colorScheme == .light {
                LinearGradient(colors: [Color(red: 0.965, green: 0.973, blue: 0.988), Color(red: 0.910, green: 0.933, blue: 0.969)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.09, green: 0.1, blue: 0.16)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }
}


extension PreviewRenderer {
    /// A week of made-up journal entries, today's still live.
    static func sampleJournal() -> [JournalEntry] {
        let calendar = Calendar.current
        let now = Date()
        func key(_ ago: Int) -> String { JournalDay.key(calendar.date(byAdding: .day, value: -ago, to: now) ?? now, calendar: calendar) }
        let apps = [JournalApp(bundleId: "com.apple.Safari", name: "Safari"), JournalApp(bundleId: "com.apple.dt.Xcode", name: "Xcode"),
                    JournalApp(bundleId: "com.apple.mail", name: "Mail")]
        let today = """
            **IronPet**
            - Filed [#628](https://github.com/example/ironpet/issues/628) (reply hotkey writes into the field) and #629 (weekly review); both handed to agents.
            - Reviewed [#625](https://github.com/example/ironpet/pull/625), the iPhone standalone work, and checked the new shortcut in Settings.
            - Looked into why the Fabrik window stuck on loading after a restart.

            **Rabbit Checkout**
            - Answered a question about magic links: customer links are signed and reusable until they expire.
            - Met for the Checkout sync and agreed to ship on Monday.

            **Mail and admin**
            - Drafted a reply to "Bookkeeping October" in Mail.
            - Read messages from Marko.
            """
        let quiet = "**IronPet**\n- Merged #626, the reply tone picker.\n- Fixed the mobile docs layout.\n\n**Mail and admin**\n- Replied to Ana about the invoice."
        return [
            JournalEntry(day: key(0), body: today, finalized: false, updated: now, screenRecorded: true, topApps: apps,
                         times: [JournalTime(name: "IronPet", minutes: 190), JournalTime(name: "Rabbit Checkout", minutes: 65)]),
            JournalEntry(day: key(1), body: quiet, finalized: true, updated: now, screenRecorded: true, topApps: Array(apps.prefix(2))),
            JournalEntry(day: key(2), body: "- Read mail.\n\n_Screen activity was not recorded._", finalized: true, updated: now, screenRecorded: false),
        ]
    }
}

// MARK: Sessions of other devices (sync step 4c)

extension PreviewRenderer {
    /// Previous chats with each device's open chat labelled (mockup 01b), a session of an unreachable Mac and of a phone with their
    /// notices (mockup 03), and a session of a reachable Mac with its device in the header. Sample devices in an in-memory database.
    static func renderSessionDevices(to dir: URL) {
        for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
            render(HistoryMenuPreview(history: sampleHistory).padding(24), to: dir, "chat-history-devices" + suffix, scheme: scheme)
        }
        guard let database = try? Database(path: nil, migrations: AppMigrations.all) else { return }
        let filesBefore = SyncFiles.shared
        SyncFiles.shared = SyncFiles(database: database)
        defer {
            SyncFiles.shared = filesBefore
            ChatDevices.shared = nil
        }
        let now = Date()
        let peers = SyncPeerStore(database: database)
        try? peers.recordSuccess(SyncPeerRecord(nodeID: "node-studio", name: "Studio Mac", kind: .mac, direction: .outbound, deviceID: "dev-studio",
                                                endpoint: URL(string: "https://studio.local:8443")), at: now.addingTimeInterval(-25 * 60))
        try? peers.recordSuccess(SyncPeerRecord(nodeID: "node-mini", name: "Mac mini", kind: .mac, direction: .outbound, deviceID: "dev-mini",
                                                endpoint: URL(string: "https://mini.local:8443")), at: now)
        try? RemoteStore(database: database).add(RemoteDevice(id: "dev-phone", name: "iPhone", created: now, lastSeen: now, nodeID: "node-phone",
                                                              kind: .phone), tokenHash: "preview-phone")
        ChatDevices.shared = ChatDevices(database: database, clients: nil, thisName: { "MacBook Pro" },
                                         connect: { $0 == "node-mini" ? PreviewSessionClient() : nil })
        let sample = ChatSession(restore: false)
        sample.loadPreview(.done)
        for (file, owner) in [("chat-session-unreachable", "node-studio"), ("chat-session-phone", "node-phone"), ("chat-session-online", "node-mini")] {
            for (suffix, scheme) in [("", ColorScheme.dark), ("-light", .light)] {
                let session = ChatSession(restore: false)
                session.open(ChatThread(id: "preview-\(owner)", title: "Review comments on PR #631", workspace: "/Users/ana/ironpet", updatedAt: now,
                                        items: sample.items, agent: "claude", owner: owner))
                render(ChatView(session: chatModel(session)).frame(width: 520, height: 640).panel(), to: dir, file + suffix, scheme: scheme)
            }
        }
    }

    private static var sampleHistory: [ChatThreadInfo] {
        let now = Date()
        func thread(_ id: String, _ title: String, _ workspace: String, owner: String? = nil, device: ChatDeviceLabel? = nil,
                    automation: String? = nil, voice: Bool? = nil) -> ChatThreadInfo {
            var info = ChatThreadInfo(id: id, title: title, workspace: workspace, updatedAt: now, agent: "claude", automation: automation,
                                      automationName: automation == nil ? nil : title, voice: voice)
            info.owner = owner
            info.device = device
            return info
        }
        return [
            thread("t1", "Fix outbox delete flake", "/Users/ana/ironpet", device: ChatDeviceLabel(name: "MacBook Pro", symbol: SharedSymbols.sourceMac)),
            thread("t2", "Plan the coupon rollout", "", owner: "node-phone", device: ChatDeviceLabel(name: "iPhone", symbol: SharedSymbols.sourceIPhone),
                   voice: true),
            thread("t3", "Triage Renovate PRs", "/Users/ana/renovate", owner: "node-studio",
                   device: ChatDeviceLabel(name: "Studio Mac", symbol: SharedSymbols.sourceMac)),
            thread("t4", "Morning brief", "", automation: "morning-brief"),
            thread("t5", "Summarise standup notes", "/Users/ana/notes"),
            thread("t6", "Review PR #631 comments", "/Users/ana/ironpet", owner: "node-studio"),
            thread("t7", "Draft release notes 1.42", "/Users/ana/ironpet"),
        ]
    }
}

/// `--render-previews` only: Previous chats as its `NSMenu` draws it, which an offscreen snapshot cannot capture. The rows, labels
/// and Delete come from the same `HistoryMenu` code the menu uses.
private struct HistoryMenuPreview: View {
    let history: [ChatThreadInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(history.enumerated()), id: \.element.id) { index, thread in
                row(thread, highlighted: index == 0)
            }
            Divider().padding(.vertical, 5)
            HStack(spacing: 6) {
                Image(systemName: "trash").frame(width: 16)
                Text("Delete a chat")
                Spacer(minLength: 24)
                Image(systemName: SharedSymbols.chevron).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 22)
        }
        .font(.system(size: 13))
        .padding(5)
        .frame(width: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
    }

    private func row(_ thread: ChatThreadInfo, highlighted: Bool) -> some View {
        HStack(spacing: 6) {
            if let symbol = HistoryMenu.symbol(thread) { Image(systemName: symbol).frame(width: 16) }
            Text(HistoryMenu.title(thread)).lineLimit(1)
            Spacer(minLength: 24)
            if let device = thread.device {
                Label(device.name, systemImage: device.symbol).foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            }
        }
        .foregroundStyle(highlighted ? Color.white : .primary)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
    }
}

/// A reachable Mac for the online preview: its chat never changes.
private struct PreviewSessionClient: RemoteSessionClient {
    func send(threadID: String, text: String, clientID: String) async throws -> RemoteSendResult { RemoteSendResult(outcome: "sent") }
    func openChat(etag: String?, agentId: String?) async throws -> ChatRead { .notModified }
    func stop(agentId: String?) async throws {}
    func image(_ image: SyncedImage) async throws -> Data { throw ClientError.timedOut }
}

/// A Calendar and Reminders store with made-up data, for the previews. It never reaches EventKit.
private struct SampleDeviceStore: DeviceCalendarStore {
    func access(for app: DeviceApp) -> PermissionStatus { app == .calendar ? .granted : .denied }
    func requestAccess(for app: DeviceApp) async -> Bool { false }
    func events(from: Date, to: Date) async throws -> [DeviceEvent] {
        [DeviceEvent(id: "e1", title: "Design review with Mira Okafor", start: from, end: from.addingTimeInterval(1800), calendar: "Work")]
    }
    func addEvent(_ draft: DeviceEventDraft) async throws -> DeviceEvent {
        DeviceEvent(id: "e2", title: draft.title, start: draft.start, end: draft.end, calendar: draft.calendar ?? "Work")
    }
    func reminders(includeCompleted: Bool, list: String?) async throws -> [DeviceReminder] { [] }
    func addReminder(_ draft: DeviceReminderDraft) async throws -> DeviceReminder { DeviceReminder(id: "r1", title: draft.title, list: draft.list ?? "Reminders") }
    func completeReminder(id: String) async throws -> DeviceReminder { DeviceReminder(id: id, title: "", isCompleted: true, list: "Reminders") }
    func calendars() async throws -> [String] { ["Work", "Home"] }
    func reminderLists() async throws -> [String] { ["Reminders"] }
}

/// Sample statuses for the Permissions preview: one in each state, and Automation with iTerm2 closed.
private struct SamplePermissionProbe: PermissionProbe {
    var microphone = PermissionStatus.notDetermined
    var calendars = PermissionStatus.denied
    func isApplicable(_ permission: SystemPermission) -> Bool { true }
    func status(_ permission: SystemPermission) async -> PermissionStatus {
        switch permission {
        case .accessibility: .granted
        case .screenRecording: .denied
        case .microphone: microphone
        case .inputMonitoring: .restricted
        case .notifications: .granted
        case .calendars: calendars
        case .reminders: .denied
        case .automationITerm: .unavailable
        }
    }
    func request(_ permission: SystemPermission) async {}
}


/// Made-up widgets for the previews and the tests: a comparison table of three laptops with a sort toggle, and a chart of monthly spend
/// with a picker for the range.
enum ChatWidgetSamples {
    static func laptops(sorted: Bool = false) -> ChatWidget {
        var rows = [["Aero 14", "$1,299", "14 h", "1.2 kg"], ["Bolt 16", "$1,899", "11 h", "1.9 kg"], ["Cedar 13", "$999", "17 h", "1.0 kg"]]
        if sorted { rows.sort { $0[1] < $1[1] } }
        let tree = DashboardNode(type: "column", children: [
            DashboardNode(type: "toggle", label: "Sort by price", value: sorted ? "true" : "false", action: "sort"),
            DashboardNode(type: "table", columns: ["Model", "Price", "Battery", "Weight"], rows: rows),
            DashboardNode(type: "button", label: "Which is cheapest?", action: "ask"),
        ])
        return ChatWidget(script: "export default { view() { return Column([]); } }", data: [:], tree: tree, title: "Three laptops")
    }

    static func spend(range: String = "6 months") -> ChatWidget {
        let months = ["Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let tree = DashboardNode(type: "column", children: [
            DashboardNode(type: "picker", style: "segmented", value: range, action: "range", options: ["6 months", "12 months"]),
            DashboardNode(type: "chart", text: "Spend per month", points: [820, 760, 910, 880, 1040, 970], labels: months, chart: "line"),
            DashboardNode(type: "unknown-future-node", text: "A node this build does not know"),
        ])
        return ChatWidget(script: "export default { view() { return Column([]); } }", data: [:], tree: tree, title: "Monthly spend")
    }

    /// A question, the tool step that showed the widget (hidden), the widget, a second one, and a reply that follows.
    static func conversation() -> [ChatItem] {
        var tool = ChatItem(kind: .tool("Ran chat_widget_show", ok: true))
        tool.run = ToolRun(name: "mcp__ironpet__chat_widget_show")
        var first = ChatItem(kind: .assistant("Cedar 13 is cheapest at $999. Aero 14 costs $1,299 and Bolt 16 costs $1,899."))
        first.widget = laptops()
        var second = ChatItem(kind: .assistant("You spent $970 in December, up from $880 in October."))
        second.widget = spend()
        return [
            ChatItem(kind: .user("Compare the three laptops I shortlisted")),
            tool,
            first,
            ChatItem(kind: .user("And what did I spend per month?")),
            second,
            ChatItem(kind: .assistant("Both are saved in this chat, so you can come back to them.")),
        ]
    }
}
