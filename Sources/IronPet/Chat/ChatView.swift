import AppKit
import ImageIO
import IronPetCore
import IronPetKit
import SwiftUI

extension View {
    /// A column of at most `maxWidth` points, centered in the width it is given. Below that it fills the width.
    /// The padding sits inside the cap when `includesPadding` is set, and outside it otherwise.
    func chatColumn(maxWidth: CGFloat, padding: CGFloat, includesPadding: Bool = false) -> some View {
        SwiftUI.Group {
            if includesPadding {
                self.padding(.horizontal, padding).frame(maxWidth: maxWidth)
            } else {
                self.frame(maxWidth: maxWidth).padding(padding)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct ChatView: View {
    @ObservedObject var session: ChatViewModel
    @ObservedObject private var config = SettingsAPI.live
    @FocusState private var inputFocused: Bool
    @State private var showSettings = false
    @State private var correction: WordCorrection?
    @State private var follow = TranscriptFollowState()
    @State private var scrollActivity = ScrollActivity()
    @State private var transcriptController = TranscriptController()
    @State private var entryCache = TranscriptEntryCache()
    @State private var lastItemID: UUID?
    @State private var lastContentKey = ""
    @Environment(\.textScale) private var textScale
    /// Long user messages the reader expanded. View state only, not saved with the thread.
    @State private var expandedMessages: Set<UUID> = []
    @State private var findQuery = ""
    /// The query after a 150 ms pause, so typing does not search and re-render on every keystroke.
    @State private var activeQuery = ""
    @State private var findMatches: [ChatFind.Match] = []
    @State private var findIndex: Int?
    @State private var findDebounce: DispatchWorkItem?
    @State private var streamRecount: DispatchWorkItem?
    @State private var findScrollTick = 0
    /// A tap on a quote asks to scroll to its original. Each tap is a new value, so tapping twice scrolls twice.
    struct JumpRequest: Equatable { let id = UUID(); let target: UUID }
    @State private var jumpTick: JumpRequest?
    @State private var highlightedID: UUID?
    @State private var highlightClear: DispatchWorkItem?
    struct SelectionAsk { let item: ChatItem; let point: CGPoint }
    /// The Ask button shown beside a text selection, with where the selection ended.
    @State private var selectionAsk: SelectionAsk?
    @State private var hoverTracker = HoverTracker()
    @State private var selectionMonitor: Any?
    @State private var selectionObserver: Any?
    /// `--render-previews` only: draw the settings popover's content on its own, since a popover can't render offscreen.
    var settingsOnly = false
    static let minimumSize = CGSize(width: 360, height: 320)
    /// The message column (assistant text, tool rows, user bubbles) stops growing here and stays centered, so lines
    /// stay readable in a wide window. The composer is the column plus its own side padding.
    static let columnWidth: CGFloat = 768
    static let composerWidth: CGFloat = 840
    /// The row SwiftUI reports at the top of the transcript. Tests compare it before and after content arrives, because
    /// the scroll offset in points moves when SwiftUI re-estimates the heights of rows that are not on screen.
    nonisolated(unsafe) static var topRowForTesting: UUID?
    /// How many times the blank viewport repair ran. Tests assert it stays 0 while rows are visible.
    nonisolated(unsafe) static var blankRepairsForTesting = 0
    /// How many times a transcript row was built. Tests assert that a streamed update builds the changed row, not all of them.
    nonisolated(unsafe) static var rowBuildsForTesting = 0
    /// Posted by a test to open or close every tool run, as a click on its header does.
    static let toggleToolRunsForTesting = Notification.Name("IronPet.toggleToolRunsForTesting")
    /// How many times the reader reached the top of the loaded rows. Tests assert it grows when scrolled up and stays 0 at the end.
    nonisolated(unsafe) static var loadEarlierCallsForTesting = 0

    var body: some View {
        if settingsOnly { settingsPopover } else { chat.environment(\.petAvatar, session.avatar) }
    }

    private var chat: some View {
        // The header and composer float as glass over the content; safe-area insets keep the first and
        // last rows clear of them at the scroll ends while letting everything scroll underneath.
        SwiftUI.Group {
            if session.items.isEmpty && session.approvals.isEmpty && session.forms.isEmpty {
                welcome
            } else {
                transcript
            }
        }
        .glassBar(.top) {
            GlassPanel {
                VStack(spacing: 0) {
                    header
                    if session.findOpen {
                        FindBar(query: $findQuery, label: findLabel, hasMatches: !findMatches.isEmpty,
                                focusTick: session.findFocusTick, step: stepFind, close: closeFind)
                    }
                }
            }
        }
        .glassBar(.bottom) { DraftObserver(draft: session.draft) { composer } }
        .frame(minWidth: Self.minimumSize.width, maxWidth: .infinity,
               minHeight: Self.minimumSize.height, maxHeight: .infinity)
        // The window has a hidden, transparent title bar; without this its 28pt safe area sits empty above the header.
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { inputFocused = true }
        .sheet(item: $correction) { item in
            WordCorrectionSheet(correction: item) { heard, spelled, add in session.correctWord(heard: heard, spelled: spelled, addToWordList: add) }
        }
        .onChange(of: findQuery) { scheduleFind() }
        .onChange(of: session.findOpen) { if !session.findOpen { resetFind() } }
        .onChange(of: session.testFind) { runTestFind() }
        .onChange(of: session.status.threadID) { findThreadChanged() }
        .onChange(of: scrollKey) { if session.findOpen { scheduleStreamRecompute() } }
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { session.fileDragActive }, set: { session.fileDragActive = $0 })) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    let saved = MacFileIntake.attach([url])
                    DispatchQueue.main.async { saved.forEach(session.attach) }
                }
            }
            return true
        }
    }

    // MARK: Header

    /// The same header as every section: the avatar and the pet's name as the title, the chat's controls on the right.
    private var header: some View {
        PageHeader(title: session.agentName ?? SettingsAPI.live.config.pet.name, leading: { PetAvatar(size: 22) }, trailing: { headerControls })
    }

    private var headerControls: some View {
        HStack(spacing: 2) {
            // A session of another device names that device, as Previous chats does (sync step 4c).
            if let device = session.sessionDevice {
                Label(device.label.name, systemImage: device.label.symbol)
                    .scaledFont(12)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.trailing, 6)
                    .help(device.notice ?? "This chat runs on \(device.label.name). Messages go there, and its agent answers.")
                    .accessibilityIdentifier("chat-device")
            }
            settingsButton
        }
    }

    /// Project, agent, model and dictation live behind one button, so the header and composer stay clear.
    private var settingsButton: some View {
        Button { showSettings.toggle() } label: { Image(systemName: SharedSymbols.chatOptions).font(.system(size: 13)) }
            .buttonStyle(CircleHoverIconStyle())
            .help("Chat settings")
            .popover(isPresented: $showSettings, arrowEdge: .bottom) { settingsPopover }
    }

    /// Laid out like System Settings: grouped cards, label on the left, value or control on the right.
    private var settingsPopover: some View {
        VStack(spacing: 10) {
            SettingsCard {
                SettingsRow("Project") { projectMenu }
                SettingsRow("Agent") { backendMenu }
                if !session.models.isEmpty { SettingsRow("Model") { modelMenu } }
                SettingsRow("Voice model", last: true) { voiceModelMenu }
            }
            SettingsCard {
                if !session.modes.isEmpty { SettingsRow("Mode") { modeMenu } }
                SettingsRow("Send voice notes automatically", last: true) {
                    Toggle("", isOn: $session.sendAfterDictation)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .pointerCursor()
                }
                .help("Send a voice note recorded in ironpet as soon as it is transcribed. Pasted, typed and Wispr Flow text is never sent automatically")
            }
            HStack(spacing: 8) {
                Button {
                    session.newChat()
                    showSettings = false
                } label: { Label("New chat", systemImage: SharedSymbols.newChat) }
                .buttonStyle(.borderedProminent)
                .pointerCursor()
                historyMenu
                Button {
                    // Notes live in the database now; the folder holds a fresh Markdown copy of each page.
                    if case .success(let folder)? = MemoryAPI.live?.exportMarkdown() { NSWorkspace.shared.open(folder) }
                    showSettings = false
                } label: { Label("Memory folder", systemImage: "brain") }
                .pointerCursor()
                .help(PetCopy.memoryFolderTooltip(PetCopy.chatName(agentName: session.agentName, mainName: config.config.pet.name)))
            }
            .controlSize(.small)
            .fixedSize()
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 360)
    }

    private var projectMenu: some View {
        Menu {
            ForEach(session.recents, id: \.self) { url in
                Button(url.lastPathComponent) { session.use(url) }
            }
            Divider()
            Button("No project (general question)", action: session.useNoProject)
            Button("Choose folder…", action: chooseFolder)
        } label: {
            Text(session.needsWorkspace ? "Choose…" : session.workspaceLabel)
        }
        .settingsValueMenu()
        .disabled(session.isRunning)
        .help("Folder the agent works in. Switching starts a new chat.")
    }

    private var historyMenu: some View {
        HistoryMenuButton(history: session.history, open: { thread in
            session.open(thread)
            showSettings = false
        }, delete: { session.delete($0) })
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 13)) }
            .buttonStyle(CircleHoverIconStyle())
            .help(help)
    }

    // MARK: Transcript

    private var welcome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            VStack(spacing: 14) {
                PetAvatar(size: 64)
                    .overlay(Circle().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1.5).padding(-4))
                    .shadow(color: Color.accentColor.opacity(0.25), radius: 14)
                if session.needsWorkspace {
                    projectPicker
                } else {
                    VStack(spacing: 4) {
                        Text("What can I help with?").scaledFont(17, weight: .semibold)
                        Text("Working in **\(session.workspaceLabel)** with \(session.agent.name)")
                            .scaledFont(12)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 12)
            hints.padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    /// Shown when the chat was opened from an app that is not a coding app.
    private var projectPicker: some View {
        VStack(spacing: 12) {
            VStack(spacing: 4) {
                Text("Which project is this about?").scaledFont(17, weight: .semibold)
                Text(PetCopy.projectPickerNote(PetCopy.chatName(agentName: session.agentName, mainName: config.config.pet.name))).scaledFont(12).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                let recents = Array(session.recents.prefix(5))
                ForEach(recents, id: \.self) { url in
                    PickerRow(symbol: "folder.fill", tint: .accentColor, title: url.lastPathComponent,
                              subtitle: url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                        session.use(url)
                    }
                    Hairline().padding(.leading, 44)
                }
                PickerRow(symbol: "bubble.left.fill", tint: .purple, title: "No project", subtitle: "General question", action: session.useNoProject)
                Hairline().padding(.leading, 44)
                PickerRow(symbol: "folder.badge.plus", tint: .gray, title: "Choose folder…", subtitle: nil, action: chooseFolder)
            }
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
            .frame(maxWidth: 300)
        }
    }

    private var hints: some View {
        HStack(spacing: 14) {
            // With voice notes on, the voice shortcut is ironpet's own; otherwise it is Wispr Flow's fn.
            if let voiceKey = VoiceController.hotkey(in: config.config).flatMap(Shortcut.display) {
                hint(SharedSymbols.microphoneActive, keys: [voiceKey], config.config.voice.holdToTalk ? "hold to talk" : "press to talk")
            } else {
                hint(SharedSymbols.microphoneActive, keys: ["fn"], "talk")
            }
            if let windowKey = ShortcutKeys.label("captureWindow") { hint("macwindow", keys: [windowKey], "window") }
            if let regionKey = ShortcutKeys.label("captureRegion") { hint("crop", keys: [regionKey], "region") }
        }
        .scaledFont(10.5)
        .foregroundStyle(.secondary)
    }

    private func hint(_ symbol: String, keys: [String], _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).scaledFont(9)
            ForEach(keys, id: \.self) { Keycap(text: $0) }
            Text(text)
        }
    }

    private var transcript: some View {
        // A table behind a representable: it makes views only for the rows near the viewport and recycles them as the reader scrolls.
        // The safe area is passed in as insets, so rows scroll under the header and the composer.
        GeometryReader { geo in
            let list = transcriptList
            TranscriptList(tail: list.tail, sharedPrefix: list.sharedPrefix, base: list.base, generation: list.generation, fullEntries: list.full,
                           environment: TranscriptEnvironment(textScale: textScale, avatar: session.avatar),
                           insets: geo.safeAreaInsets, controller: transcriptController, activity: scrollActivity,
                           isPinned: { follow.pinned },
                           onMetrics: { metrics, userDriven in scrollMetricsChanged(metrics, userDriven: userDriven) })
                .ignoresSafeArea()
        }
        .frame(maxHeight: .infinity)
        .softScrollEdges()
        .overlay(alignment: .bottom) {
            if follow.newBelow {
                Button {
                    follow.jumpedToLatest()
                    scrollToEnd()
                } label: {
                    Label("Jump to latest", systemImage: SharedSymbols.jumpToLatest)
                        .scaledFont(11.5, weight: .medium)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .chromeGlass(in: Capsule())
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .padding(.bottom, 8)
                .transition(.opacity)
                .accessibilityIdentifier("jump-to-latest")
            }
        }
        .onChange(of: scrollKey) {
            // Streaming only follows the end while the reader is there. Sending a message always jumps to it.
            // Only a new user message typed here jumps. While the agent works the last item stays that message,
            // and every status change must not drag a reader who scrolled up back down.
            let last = session.items.last
            var readerSent = false
            if last?.id != lastItemID, case .user = last?.kind, last?.origin == nil { readerSent = true }
            lastItemID = last?.id
            let contentKey = "\(session.items.count)-\(session.approvals.count)-\(session.forms.count)-\(lastAssistantLength)"
            follow.contentArrived(readerSent: readerSent, newContent: contentKey != lastContentKey)
            lastContentKey = contentKey
            // With the find bar on a match, the view stays on it; only sending jumps away.
            guard follow.pinned, currentFindMatch == nil || readerSent else { return }
            scrollToEnd()
        }
        .onAppear {
            lastItemID = session.items.last?.id
            lastContentKey = "\(session.items.count)-\(session.approvals.count)-\(session.forms.count)-\(lastAssistantLength)"
            // Back from another pet's chat: the row the reader had at the top comes back to the top.
            if let row = session.savedTopRow, session.items.contains(where: { $0.id == row }) {
                // After the table's first layout, which reports the end of a fresh list and would pin the reader again.
                // The rows above it are measured as they come near, which moves it, so it is put back a few times.
                for delay in [0.15, 0.5, 1.0, 1.6] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        guard transcriptController.topRowID != AnyHashable(row) else { return }
                        follow.leftTheEnd()
                        scrollActivity.noteProgrammaticScroll()
                        transcriptController.scroll(to: AnyHashable(row), anchor: .top)
                    }
                }
            } else {
                scrollToEnd()
            }
        }
        .onChange(of: findScrollTick) { revealCurrentMatch() }
        .overlay { selectionButton }
        .onAppear(perform: installSelectionMonitor)
        .onDisappear {
            session.savedTopRow = follow.pinned ? nil : transcriptController.topRowID?.base as? UUID
            if let monitor = selectionMonitor { NSEvent.removeMonitor(monitor); selectionMonitor = nil }
            if let observer = selectionObserver { NotificationCenter.default.removeObserver(observer); selectionObserver = nil }
            hoverTracker.refresh?.cancel()
            selectionAsk = nil
        }
        .onChange(of: jumpTick) { if let request = jumpTick { jump(to: request.target) } }
    }

    private func scrollToEnd() {
        scrollActivity.noteProgrammaticScroll()
        transcriptController.scrollToEnd()
    }

    /// The table reports each scroll. Only a change that is not the app's own and not a re-wrap can unpin the reader.
    private func scrollMetricsChanged(_ metrics: ScrollMetrics, userDriven: Bool) {
        var next = follow
        next.geometryChanged(distanceFromBottom: Double(metrics.distanceFromBottom), userDriven: userDriven)
        if next != follow { follow = next }
        loadEarlierIfAtTop(metrics)
    }

    /// Reaching the top of the loaded rows asks for the next older page. Only a reader who is away from the end is at the top:
    /// a chat shorter than two viewports has its first row in view already and asks nothing. When rows arrive above, the table
    /// keeps the reader on the row they were reading.
    private func loadEarlierIfAtTop(_ metrics: ScrollMetrics) {
        let offsetFromTop = metrics.contentHeight - metrics.viewportHeight - metrics.distanceFromBottom
        guard !follow.pinned, offsetFromTop < 120, metrics.contentHeight > metrics.viewportHeight * 2 else { return }
        loadEarlier()
    }

    /// The entry point that fetches the page of messages older than the first loaded one from the store. The model makes one request
    /// at a time and none once the thread has nothing older; the table keeps the reader on their row when the rows arrive above.
    func loadEarlier() {
        ChatView.loadEarlierCallsForTesting += 1
        Task { @MainActor in await session.loadEarlier() }
    }

    /// The rows of the table: every group of items the chat holds, then the cards at the end. The groups come from a cache that
    /// rebuilds only the groups a change touches and the ones after them.
    private var transcriptList: (tail: [TranscriptEntry], sharedPrefix: Int, base: Int, generation: Int, full: () -> [TranscriptEntry]) {
        let highlights = findHighlights
        let context = TranscriptEntryCache.Context(
            finds: highlights, highlighted: highlightedID, expanded: expandedMessages,
            deviceOnline: session.sessionDevice?.access == .online, voiceRetry: session.voiceRetryItem,
            speaking: config.config.speech.canSpeak ? session.speakingID : nil, canSpeak: config.config.speech.canSpeak, scale: textScale)
        let result = entryCache.update(items: session.items, context: context) { group in
            var entry = TranscriptEntry(id: group.id, key: rowKey(group, highlights: highlights),
                                        content: { AnyView(groupView(group, highlights: highlights)) })
            switch group {
            case .tools(let items):
                entry.fixedHeight = 16 + 22 * CGFloat(items.count)
            case .item(let item):
                switch item.kind {
                case .user(let text): entry.characters = text.utf8.count; entry.fixedHeight = 40
                case .assistant(let text):
                    if ChatWidgetPresentation.kind(for: item) == .widget, let widget = item.widget {
                        entry.fixedHeight = ChatWidgetPresentation.estimatedHeight(widget, scale: textScale)
                    } else {
                        entry.characters = text.utf8.count; entry.fixedHeight = 34
                    }
                case .screenshot: entry.fixedHeight = 120
                case .error(let text): entry.characters = text.utf8.count; entry.fixedHeight = 50
                case .notice(let text): entry.characters = text.utf8.count; entry.fixedHeight = 28
                case .form, .tool: entry.fixedHeight = 80
                }
            }
            return entry
        }
        var cards: [TranscriptEntry] = []
        if session.showsTyping {
            cards.append(TranscriptEntry(id: "typing", key: nil, fixedHeight: 28, content: { AnyView(TypingIndicator()) }))
        }
        for approval in session.approvals {
            cards.append(TranscriptEntry(id: approval.id, key: nil, fixedHeight: 140, content: { AnyView(approvalCard(approval)) }))
        }
        for pending in session.forms {
            cards.append(TranscriptEntry(id: pending.id, key: nil, fixedHeight: 140, content: { AnyView(ElicitationCard(session: session, pending: pending)) }))
        }
        if let agent = session.runtimeOffer {
            cards.append(TranscriptEntry(id: "runtime", key: nil, fixedHeight: 120, content: {
                if session.agent.id == BuiltinAgent.id {
                    AnyView(BuiltinAgentCard(session: session))
                } else if session.agent.id == ClaudeAgent.id {
                    AnyView(ClaudeAgentCard(session: session))
                } else {
                    AnyView(runtimeCard(agent))
                }
            }))
        }
        if !session.signInOptions.isEmpty {
            cards.append(TranscriptEntry(id: "signin", key: nil, fixedHeight: 120, content: {
                session.agent.id == ClaudeAgent.id ? AnyView(ClaudeSignInCard(session: session)) : AnyView(signInCard)
            }))
        }
        // Taken now, not when the table asks: a later evaluation of the body may have moved the cache on by then.
        let all = entryCache.all
        return (Array(result.tail) + cards, result.sharedPrefix, result.base, result.generation, { all + cards })
    }

    // MARK: Find

    private var currentFindMatch: ChatFind.Match? {
        guard session.findOpen, let findIndex, findMatches.indices.contains(findIndex) else { return nil }
        return findMatches[findIndex]
    }

    private var findLabel: String {
        ChatFind.label(query: activeQuery, count: findMatches.count, index: findIndex)
    }

    /// Rows that hold a match, with what each needs to draw.
    private var findHighlights: [UUID: ChatFind.RowHighlight] {
        guard session.findOpen else { return [:] }
        return ChatFind.highlights(query: activeQuery, matches: findMatches, current: currentFindMatch)
    }

    private func scheduleFind() {
        findDebounce?.cancel()
        let work = DispatchWorkItem {
            activeQuery = findQuery
            recomputeFind(keepCurrent: false)
            searchStoredMatches()
            jumpToFind()
        }
        findDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// A streaming reply changes the transcript on every token. Recount at most once per pause so a long chat stays responsive.
    private func scheduleStreamRecompute() {
        // Keep the pending recount instead of re-arming it, or a fast stream would never let it run.
        guard findQuery == activeQuery, streamRecount == nil else { return }
        let work = DispatchWorkItem {
            streamRecount = nil
            recomputeFind(keepCurrent: true)
        }
        streamRecount = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Recounts after the query or the transcript changed. A streaming reply keeps the current match in place.
    private func recomputeFind(keepCurrent: Bool) {
        let matches = session.matches(for: activeQuery)
        // A new query restarts at the first match even when the set of matches did not change.
        guard matches != findMatches || !keepCurrent else {
            if !keepCurrent { findIndex = matches.isEmpty ? nil : 0 }
            return
        }
        let previous = keepCurrent ? currentFindMatch : nil
        let previousIndex = findIndex
        findMatches = matches
        findIndex = ChatFind.reconcile(current: previous, previousIndex: previousIndex, in: matches)
    }

    /// `/test/find` in test mode: opens the bar, types the query and steps, as the keys do.
    private func runTestFind() {
        guard let request = session.testFind else { return }
        session.findOpen = true
        if let query = request.query { findQuery = query }
        for _ in 0..<max(request.steps, 0) { stepFind(1) }
    }

    private func stepFind(_ delta: Int) {
        // A pending debounce would replace the matches right after stepping, so apply the typed query first.
        if findQuery != activeQuery {
            findDebounce?.cancel()
            activeQuery = findQuery
            recomputeFind(keepCurrent: false)
            if delta < 0, !findMatches.isEmpty { findIndex = findMatches.count - 1 }
            searchStoredMatches()
            jumpToFind()
            return
        }
        guard let next = ChatFind.step(from: findIndex, count: findMatches.count, by: delta) else { return }
        findIndex = next
        jumpToFind()
    }

    /// Another thread opened with find open: the matches are the new thread's, from its window and from its store.
    private func findThreadChanged() {
        guard session.findOpen, !activeQuery.isEmpty else { return }
        Task { @MainActor in
            await session.settle()
            recomputeFind(keepCurrent: false)
            searchStoredMatches()
        }
    }

    /// Counts the query in the saved thread, which holds messages the window does not, and recounts when the answer arrives. The
    /// current match stays while it exists.
    private func searchStoredMatches() {
        let query = activeQuery
        guard session.hasEarlier, !query.isEmpty else { return }
        Task { @MainActor in
            await session.searchStore(query)
            guard query == activeQuery else { return }
            recomputeFind(keepCurrent: true)
        }
    }

    /// Scrolls to the current match. A match in a message the window does not hold loads the page around it first, so the row exists
    /// when `revealCurrentMatch` looks for it.
    private func jumpToFind() {
        guard let match = currentFindMatch, !session.items.contains(where: { $0.id == match.item }) else { findScrollTick += 1; return }
        Task { @MainActor in
            _ = await session.load(through: match.item)
            findScrollTick += 1
        }
    }

    private func closeFind() {
        if let panel = NSApp.keyWindow as? IronPetPanel {
            panel.dismissFind()
            return
        }
        session.findOpen = false
        DispatchQueue.main.async { inputFocused = true }
    }

    private func resetFind() {
        findDebounce?.cancel()
        streamRecount?.cancel()
        streamRecount = nil
        findQuery = ""
        activeQuery = ""
        findMatches = []
        findIndex = nil
    }

    /// The one way to scroll the transcript to a find match: the table scrolls to the row holding the current match, builds
    /// it if it was not on screen, and the row draws the highlight from `findHighlights`. A row that is not in the table
    /// yet (an older page that is still loading) is scrolled to as soon as it arrives.
    func revealCurrentMatch() {
        guard let match = currentFindMatch else { return }
        reveal(itemID: match.item, anchor: .center)
    }

    /// Scrolls to the row that holds the item. A match is somewhere in the history, so streaming must not pull the view back to the end.
    private func reveal(itemID: UUID, anchor: TranscriptAnchor) {
        let target = groupedItems.first { group in group.items.contains { $0.id == itemID } }?.id ?? itemID
        follow.leftTheEnd()
        scrollActivity.noteProgrammaticScroll()
        transcriptController.scroll(to: target, anchor: anchor)
    }

    /// Which message the pointer is over. A plain object, not state, so moving the pointer does not re-render the transcript.
    final class HoverTracker {
        var current: UUID?
        /// The message the pointer was over at mouse-down. A drag that ends outside the row still selected text there.
        var pressed: UUID?
        var buttonFrame: CGRect = .zero
        /// The pending re-read of the selection. Not state, because it is set while SwiftUI updates a view.
        var refresh: DispatchWorkItem?
    }

    private func hoverChanged(_ id: UUID, _ hovering: Bool) {
        if hovering { hoverTracker.current = id } else if hoverTracker.current == id { hoverTracker.current = nil }
    }

    /// Asks about the text selected in `item`. With nothing selected it replies to the whole message.
    private func askAbout(_ item: ChatItem) {
        session.reply(to: item, selection: SelectionProbe.selectedText())
        selectionAsk = nil
    }

    private func copyText(_ item: ChatItem, _ whole: String) {
        let text = SelectionProbe.selectedText(keepOnPasteboard: true)
        if text == nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(whole, forType: .string)
        }
    }

    /// After a mouse-up, checks whether text is selected in the message under the pointer and shows the Ask button there.
    private func selectionMayHaveChanged(_ event: NSEvent) {
        if selectionAsk != nil, hoverTracker.buttonFrame.contains(CGPoint(x: event.locationInWindow.x, y: event.locationInWindow.y)) { return }
        let pressed = hoverTracker.pressed
        hoverTracker.pressed = nil
        guard let window = event.window, window == NSApp.keyWindow else {
            SelectionProbe.logSkip(.notKeyWindow, source: "mouse-up")
            selectionAsk = nil
            return
        }
        let point = CGPoint(x: event.locationInWindow.x, y: (window.contentView?.bounds.height ?? 0) - event.locationInWindow.y)
        let hovered = pressed ?? hoverTracker.current
        DispatchQueue.main.async {
            // A reply's text view names its message, so the answer does not depend on where the pointer was.
            var reason = SelectionProbe.Skip.noSelectionOwner
            if let view = window.firstResponder as? ChatTextView {
                switch SelectionProbe.resolveAnchor(for: view) {
                case .success(let anchor):
                    if let item = session.items.first(where: { $0.id == anchor.id }) {
                        selectionAsk = SelectionAsk(item: item, point: point)
                        return
                    }
                    reason = .messageGone
                case .failure(let skip):
                    reason = skip
                }
            } else if let hovered, let item = session.items.first(where: { $0.id == hovered }), SelectionProbe.selectedText() != nil {
                selectionAsk = SelectionAsk(item: item, point: point)
                return
            }
            SelectionProbe.logSkip(reason, source: "mouse-up")
            selectionAsk = nil
        }
    }

    /// Re-reads the selection in the focused reply and moves the button to its end, or hides the button when it is empty.
    /// Covers selections that end without a mouse-up, such as shift-arrow, and the button after a scroll or a streamed update.
    private func refreshSelectionAsk() {
        hoverTracker.refresh?.cancel()
        let work = DispatchWorkItem {
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            guard let view = NSApp.keyWindow?.firstResponder as? ChatTextView else {
                if selectionAsk != nil { SelectionProbe.logSkip(.focusNotInReply, source: "refresh") }
                return
            }
            switch SelectionProbe.resolveAnchor(for: view) {
            case .success(let anchor):
                if let item = session.items.first(where: { $0.id == anchor.id }) {
                    selectionAsk = SelectionAsk(item: item, point: anchor.point)
                } else {
                    SelectionProbe.logSkip(.messageGone, source: "refresh")
                }
            case .failure(let skip):
                SelectionProbe.logSkip(skip, source: "refresh")
                if selectionAsk?.item.id == view.messageID { selectionAsk = nil }
            }
        }
        hoverTracker.refresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func installSelectionMonitor() {
        if selectionObserver == nil {
            selectionObserver = NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main) { note in
                guard note.object is ChatTextView else { return }
                MainActor.assumeIsolated { refreshSelectionAsk() }
            }
        }
        guard selectionMonitor == nil else { return }
        selectionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .scrollWheel]) { event in
            if event.type == .leftMouseDown { hoverTracker.pressed = hoverTracker.current; return event }
            if event.type == .scrollWheel {
                if selectionAsk != nil {
                    SelectionProbe.logSkip(.scrolling, source: "scroll")
                    selectionAsk = nil
                }
                refreshSelectionAsk()
            } else { selectionMayHaveChanged(event) }
            return event
        }
    }

    @ViewBuilder
    private var selectionButton: some View {
        if let ask = selectionAsk {
            GeometryReader { geo in
                let origin = geo.frame(in: .global).origin
                Button {
                    askAbout(ask.item)
                } label: {
                    Label("Ask about this", systemImage: SharedSymbols.reply)
                        .scaledFont(11.5, weight: .medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .chromeGlass(in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ask-about-selection")
                .pointerCursor()
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                    // The monitor compares against window coordinates with a bottom-left origin.
                    let height = NSApp.keyWindow?.contentView?.bounds.height ?? 0
                    hoverTracker.buttonFrame = CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
                }
                .position(x: min(max(ask.point.x - origin.x + 70, 80), geo.size.width - 80),
                          y: min(max(ask.point.y - origin.y + 24, 20), geo.size.height - 20))
            }
        }
    }

    /// Scrolls to the original message of a quote and highlights it briefly. Nothing happens when it is gone.
    private func jump(to id: UUID) {
        guard session.items.contains(where: { $0.id == id }) else { return }
        reveal(itemID: id, anchor: .center)
        highlightedID = id
        highlightClear?.cancel()
        let clear = DispatchWorkItem { highlightedID = nil }
        highlightClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: clear)
    }

    private var scrollKey: String {
        "\(session.items.count)-\(session.approvals.count)-\(session.forms.count)-\(session.isRunning)-\(lastAssistantLength)"
    }

    private var lastAssistantLength: Int {
        if case .assistant(let text) = session.items.last?.kind { return text.count }
        return 0
    }

    private var groupedItems: [TranscriptGroup] {
        TranscriptGroup.make(session.items[...])
    }

    /// Everything but the action closures that decides how `group` draws. Equal keys mean the row draws the same.
    private func rowKey(_ group: TranscriptGroup, highlights: [UUID: ChatFind.RowHighlight]) -> TranscriptRowKey {
        let items = group.items
        var key = TranscriptRowKey(items: items, finds: items.map { highlights[$0.id] })
        switch group {
        case .tools:
            key.ranOn = items.map { session.toolRanOn($0) }
        case .item(let item):
            key.highlighted = highlightedID == item.id
            key.expanded = expandedMessages.contains(item.id)
            key.deviceOnline = session.sessionDevice?.access == .online
            key.voiceRetry = session.voiceRetryItem == item.id
            if case .assistant = item.kind, config.config.speech.canSpeak { key.speaking = session.speakingID == item.id }
            key.problem = session.widgetProblems[item.id]
        }
        return key
    }

    @ViewBuilder
    private func groupView(_ group: TranscriptGroup, highlights: [UUID: ChatFind.RowHighlight]) -> some View {
        let _ = { ChatView.rowBuildsForTesting += 1 }()
        switch group {
        case .tools(let items):
            ToolSteps(items: items, finds: items.compactMap { item in highlights[item.id].map { (item.id, $0) } }, ranOn: session.toolRanOn)
        case .item(let item):
            switch item.kind {
            case .user(let text):
                UserBubble(text: text, date: item.date, reply: item.reply, selection: item.selection, highlighted: highlightedID == item.id,
                           onReply: { session.reply(to: item) }, onQuoteTap: { if let reply = item.reply { jumpTick = JumpRequest(target: reply.itemID) } },
                           onAsk: { askAbout(item) }, onCopy: { copyText(item, text) },
                           onCorrect: { correction = WordCorrection(heard: SelectionProbe.selectedText() ?? "") },
                           onHoverChange: { hoverChanged(item.id, $0) },
                           source: item.origin, sender: item.sender, answeredBy: item.answeredBy, find: highlights[item.id],
                           fromHelper: item.isFromHelper,
                           expanded: expandedMessages.contains(item.id),
                           onToggleExpand: { if !expandedMessages.insert(item.id).inserted { expandedMessages.remove(item.id) } })
            case .screenshot(let path):
                HStack {
                    Spacer(minLength: 60)
                    if SyncedImage(reference: path) != nil {
                        SyncedThumbnail(reference: path, height: 110, load: session.syncedImage, reachable: session.sessionDevice?.access == .online)
                    } else {
                        Thumbnail(path: path, height: 110)
                    }
                }
            case .assistant(let text) where item.widget != nil && ChatWidgetPresentation.kind(for: item) == .widget:
                ChatWidgetRow(itemID: item.id, widget: item.widget.unsafelyUnwrapped, problem: session.widgetProblems[item.id],
                              onClick: { handler in Task { await session.widgetClick(item: item.id, handler: handler, value: nil) } },
                              onValue: { event in await session.widgetClick(item: item.id, handler: event.action, value: event.value) },
                              onReply: { session.reply(to: item) }, onAsk: { askAbout(item) }, onCopy: { copyText(item, text) },
                              highlighted: highlightedID == item.id,
                              speech: config.config.speech.canSpeak ? SpeakButton.State(speaking: session.speakingID == item.id,
                                                                                       toggle: { session.toggleSpeech(item) }) : nil)
                    .equatable()
            case .assistant(let text):
                AssistantBubble(text: text, date: item.date, highlighted: highlightedID == item.id,
                                onReply: { session.reply(to: item) }, onAsk: { askAbout(item) }, onCopy: { copyText(item, text) },
                                onHoverChange: { hoverChanged(item.id, $0) }, find: highlights[item.id],
                                speech: config.config.speech.canSpeak ? SpeakButton.State(speaking: session.speakingID == item.id,
                                                                                         toggle: { session.toggleSpeech(item) }) : nil)
                    .environment(\.chatMessageID, item.id)
            case .tool:
                EmptyView()
            case .form(let record):
                ElicitationRecordCard(record: record)
            case .notice(let text):
                SystemNoticeRow(text: text)
            case .error(let text):
                VStack(alignment: .leading, spacing: 8) {
                    Label { ChatFind.text(AttributedString(text), segment: 0, find: highlights[item.id]) } icon: { Image(systemName: SharedSymbols.warning) }
                        .scaledFont(12)
                        .foregroundStyle(.red)
                    if session.voiceRetryItem == item.id {
                        Button("Retry", action: session.retryVoice)
                            .pointerCursor()
                            .controlSize(.small)
                            .help("Send the same recording again")
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func approvalCard(_ approval: ChatApprovalInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(session.approvalHeading(approval), systemImage: SharedSymbols.approval)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(.orange)
            if !approval.detail.isEmpty {
                Text(approval.detail)
                    .scaledFont(11.5, design: .monospaced)
                    .lineLimit(10)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            if let options = approval.options, !options.isEmpty {
                // Exactly the agent's options, in its order and with its labels, whatever kinds they are.
                let allowOnceID = options.first { $0.kind == "allow_once" }?.id
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(options) { option in
                        Button { session.decide(approval, option: option) } label: {
                            Text(option.name).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(ApprovalOptionStyle(kind: option.kind, first: option.id == options.first?.id))
                        .pointerCursor()
                        .modifier(AllowShortcut(active: option.id == allowOnceID))
                    }
                }
            } else {
                HStack {
                    Button { session.decide(approval, allow: true) } label: {
                        Label("Allow", systemImage: SharedSymbols.allow).frame(minWidth: 70)
                    }
                    .buttonStyle(.borderedProminent)
                    .pointerCursor()
                    .catalogShortcut("chat.allow")
                    Button { session.decide(approval, allow: false) } label: {
                        Label("Deny", systemImage: SharedSymbols.deny).frame(minWidth: 70)
                    }
                    .buttonStyle(.bordered)
                    .pointerCursor()
                    Spacer()
                }
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.5)))
    }

    private func runtimeCard(_ agent: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(agent) needs a JavaScript runtime", systemImage: "arrow.down.circle")
                .scaledFont(13, weight: .semibold)
            Text("ironpet runs \(agent) through a small adapter. It needs Node 22 or newer, which it did not find. It can download Bun \(BunRuntime.version) (\(BunRuntime.sizeDescription)) from github.com/oven-sh/bun, check it against the published SHA-256 and keep it in ~/.ironpet/runtime.")
                .scaledFont(12)
                .foregroundStyle(.secondary)
            HStack {
                Button { session.installRuntime() } label: {
                    Text(session.installingRuntime ? "Downloading…" : "Download Bun").frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .pointerCursor()
                .disabled(session.installingRuntime)
                Button("Not now") { session.declineRuntime() }
                    .buttonStyle(.bordered)
                    .pointerCursor()
                    .disabled(session.installingRuntime)
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.4)))
    }

    private var signInCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Sign in to \(session.agent.name)", systemImage: "person.crop.circle.badge.exclamationmark")
                .scaledFont(13, weight: .semibold)
            HStack {
                ForEach(session.signInOptions) { method in
                    Button(method.name) { session.signIn(method) }
                        .buttonStyle(.borderedProminent)
                        .pointerCursor()
                        .help(method.detail)
                }
                Button("Try again") { session.retryAfterFix() }
                    .buttonStyle(.bordered)
                    .pointerCursor()
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.4)))
    }

    // MARK: Composer

    /// Laid out like Telegram: a round attach button, the field in its own glass capsule, a round mic button, and a send button inside the capsule while there is something to send.
    private var composer: some View {
        VStack(spacing: 8) {
            // The composer is a bar over the transcript, so the popup floats over the history like Telegram's.
            let matches = session.slashMatches
            if !matches.isEmpty {
                SlashPopup(commands: matches, selection: min(session.slash.selection, matches.count - 1), pick: session.completeSlash)
            }
            // The capsule keeps its row while hidden, so the field does not move when it appears or disappears.
            BackgroundCapsuleButton(session: session)
                .frame(maxWidth: .infinity)
            queueRows
            if let notice = session.sessionDevice?.notice {
                ReadOnlyNotice(symbol: session.sessionDevice?.label.symbol ?? SharedSymbols.otherDevice, text: notice, newChat: session.newChat)
            }
            composerBar
                .disabled(session.sessionDevice?.notice != nil)
        }
        .chatColumn(maxWidth: Self.composerWidth, padding: 12, includesPadding: true)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .onChange(of: session.voice.phase) { _, phase in
            if phase == .idle { inputFocused = true }
        }
        .onChange(of: session.spokenInChat) { _, inChat in
            // The field comes back in this same pass, so focus it on the next run loop.
            if !inChat { DispatchQueue.main.async { inputFocused = true } }
        }
    }

    private var composerBar: some View {
        GlassGroup {
            HStack(alignment: .bottom, spacing: 8) {
                if voiceActive {
                    VoiceCancelButton(help: session.voice.phase == .transcribing ? "Cancel transcription" : "Discard recording",
                                      action: session.voice.cancel)
                } else if voiceModeRecorder != nil {
                    VoiceCancelButton(help: "End voice mode (Esc)", label: "End voice mode", action: session.toggleSpoken)
                        .accessibilityIdentifier("voice-mode-button")
                } else {
                    Button(action: chooseFiles) { Image(systemName: SharedSymbols.attach) }
                        .buttonStyle(GlassCircleButtonStyle())
                        .help(session.sessionDevice == nil ? "Attach files" : "Files stay on this Mac: only text goes to another device's chat")
                        .disabled(session.sessionDevice != nil)
                }
                composerField
                if voiceActive {
                    VoiceStopButton(transcribing: session.voice.phase == .transcribing,
                                    help: session.voice.phase == .opening ? "Cancel recording" : "Stop and transcribe",
                                    label: "Stop recording", action: session.voice.stop)
                } else if let recorder = voiceModeRecorder {
                    VoiceModeStopButton(recorder: recorder, session: session)
                } else if config.config.voice.enabled {
                    VoiceButton(session: session)
                }
            }
        }
    }

    private var voiceActive: Bool { session.voice.phase != .idle }
    /// The recorder while voice mode runs in the open chat. The composer then looks like a voice note recording.
    private var voiceModeRecorder: SpokenMessageRecorder? { session.spokenInChat ? session.spokenRecorder : nil }

    private var composerField: some View {
        SwiftUI.Group {
            if voiceActive {
                VoiceBar(voice: session.voice)
            } else if let recorder = voiceModeRecorder {
                RecorderVoiceBar(recorder: recorder)
            } else {
                composerInput
            }
        }
        .padding(4)
        .frame(minHeight: GlassCircleButtonStyle.size)
        .overlay(alignment: .bottomTrailing) {
            if !voiceActive, voiceModeRecorder == nil {
                inlineSendButton
                    .padding(Self.capsuleInset)
            }
        }
        .animation(.easeOut(duration: 0.12), value: session.canSend)
        .animation(.easeOut(duration: 0.12), value: session.isRunning)
        .chromeGlass(in: RoundedRectangle(cornerRadius: GlassCircleButtonStyle.size / 2, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if !voiceActive, voiceModeRecorder == nil { inputFocused = true } }
        .animation(.easeOut(duration: 0.12), value: inputFocused)
    }

    /// Gap between the send capsule and the field's top, bottom and trailing edges.
    private static let capsuleInset: CGFloat = 6
    private static let capsuleHeight: CGFloat = GlassCircleButtonStyle.size - 2 * capsuleInset
    private static let capsuleWidth: CGFloat = (capsuleHeight * 1.375).rounded()
    /// Width the capsule takes at the field's trailing edge, so text wraps before it.
    private static let inlineSendWidth: CGFloat = capsuleWidth + capsuleInset

    private var composerAction: ComposerAction {
        // The voice bar replaces the field, so a draft left over cannot hide the End capsule.
        ComposerAction.current(canSend: session.canSend && !session.spokenInChat, running: session.isRunning, voiceAvailable: config.config.voice.enabled,
                               voiceModeOn: session.spokenActive, voiceIdle: session.voice.phase == .idle)
    }

    /// Width the capsules take at the field's trailing edge. Stop and End voice mode together need two.
    private static func trailingInset(for action: ComposerAction) -> CGFloat {
        action == .stopAndEndVoiceMode ? 2 * capsuleWidth + 4 + capsuleInset : inlineSendWidth
    }

    /// What the capsule at the field's bottom-right corner does now: Stop while a turn runs and nothing is typed, Send once there is
    /// something to send, otherwise voice mode (or a disabled Send when voice notes are off). The same rules as the iPhone's.
    @ViewBuilder
    private var inlineSendButton: some View {
        switch composerAction {
        case .stop:
            stopCapsule
        case .send:
            capsuleButton(SharedSymbols.send, fill: Color.accentColor, foreground: .white,
                          help: session.isRunning ? "Queue (Enter)" : "Send (Enter)", action: session.send)
                .accessibilityLabel("Send").accessibilityIdentifier("send-button")
        case .startVoiceMode:
            capsuleButton("waveform", fill: Color.primary.opacity(0.1), foreground: .primary, help: "Start voice mode",
                          action: session.toggleSpoken)
                .accessibilityLabel("Voice mode").accessibilityIdentifier("voice-mode-button")
        case .endVoiceMode:
            endVoiceModeCapsule(symbol: SharedSymbols.stop)
        case .stopAndEndVoiceMode:
            HStack(spacing: 4) {
                stopCapsule
                endVoiceModeCapsule(symbol: "waveform")
            }
        case .voiceModeBusy:
            capsuleButton("waveform", fill: Color.primary.opacity(0.1), foreground: .secondary, help: "Voice mode", action: {})
                .disabled(true)
                .accessibilityLabel("Voice mode").accessibilityIdentifier("voice-mode-button")
        case .sendDisabled:
            capsuleButton(SharedSymbols.send, fill: Color.primary.opacity(0.1), foreground: .secondary, help: "Send (Enter)", action: {})
                .disabled(true)
                .accessibilityLabel("Send").accessibilityIdentifier("send-button")
        }
    }

    private var stopCapsule: some View {
        capsuleButton(SharedSymbols.stop, fill: .red, foreground: .white,
                      help: session.spokenActive ? "Stop" : "Stop (Esc)", action: session.stop)
            .accessibilityLabel("Stop").accessibilityIdentifier("stop-button")
    }

    private func endVoiceModeCapsule(symbol: String) -> some View {
        capsuleButton(symbol, fill: .red, foreground: .white, help: "End voice mode (Esc)", action: session.toggleSpoken)
            .accessibilityLabel("End voice mode").accessibilityIdentifier("voice-mode-button")
    }

    private var composerInput: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selection = session.attachedSelection {
                HStack(spacing: 4) {
                    SelectionContextChip(selection: selection)
                    Button { session.attachedSelection = nil } label: {
                        Image(systemName: SharedSymbols.removeAttachment).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove selection (Esc)")
                    .accessibilityLabel("Remove selection")
                    .accessibilityIdentifier("selection-cancel")
                    .pointerCursor()
                }
                .padding(.horizontal, 4)
                .padding(.top, 4)
            }
            if let reply = session.replyingTo {
                HStack(spacing: 4) {
                    ReplyQuote(reply: reply)
                    Button { session.replyingTo = nil } label: {
                        Image(systemName: SharedSymbols.removeAttachment).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel reply (Esc)")
                    .accessibilityLabel("Cancel reply")
                    .accessibilityIdentifier("reply-cancel")
                    .pointerCursor()
                }
                .padding(.horizontal, 4)
                .padding(.top, 4)
            }
            if !session.attachments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(session.attachments, id: \.self) { url in
                        Thumbnail(path: url.path, height: 48)
                            .overlay(alignment: .topTrailing) {
                                Button { session.attachments.removeAll { $0 == url } } label: {
                                    Image(systemName: SharedSymbols.removeAttachment).foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .pointerCursor()
                                .padding(2)
                            }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 4)
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(session.isRunning ? "\(session.agentName ?? SettingsAPI.live.config.pet.name) is working. Enter queues your message." : "Ask \(session.agentName ?? SettingsAPI.live.config.pet.name)…", text: $session.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .scaledFont(13.5)
                    .lineLimit(1...8)
                    .focused($inputFocused)
                    .onSubmit(session.send)
                    // Return sends; Shift-Return adds a line break at the caret (Option-Return already did).
                    .onKeyPress(.return, phases: .down) { press in
                        if !press.modifiers.contains(.shift), session.completeSlash() { return .handled }
                        guard press.modifiers.contains(.shift) else { return .ignored }
                        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                        return .handled
                    }
                    .onKeyPress(.tab, phases: .down) { _ in session.completeSlash() ? .handled : .ignored }
                    .onKeyPress(.upArrow, phases: .down) { _ in
                        guard !session.slashMatches.isEmpty else { return .ignored }
                        session.moveSlashSelection(-1)
                        return .handled
                    }
                    .onKeyPress(.downArrow, phases: .down) { _ in
                        guard !session.slashMatches.isEmpty else { return .ignored }
                        session.moveSlashSelection(1)
                        return .handled
                    }
                    .onKeyPress(.escape, phases: .down) { _ in
                        if session.dismissSlash() { return .handled }
                        if session.replyingTo != nil {
                            session.replyingTo = nil
                            return .handled
                        }
                        guard session.attachedSelection != nil else { return .ignored }
                        session.attachedSelection = nil
                        return .handled
                    }
                    .onChange(of: session.replyFocusTick) { inputFocused = true }
                    .onChange(of: session.input) { old, new in session.inputChanged(from: old, to: new) }
                    // The system focus ring is a rectangle; inside the rounded field it showed as a line at each end.
                    .focusEffectDisabled()
                    .padding(.leading, 10)
                    .padding(.trailing, voiceActive ? 10 : Self.trailingInset(for: composerAction))
                    .padding(.vertical, 5)
            }
        }
    }

    @ViewBuilder
    private var queueRows: some View {
        if !session.queue.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(session.queue) { message in
                    HStack(spacing: 6) {
                        Image(systemName: SharedSymbols.sentAt).scaledFont(10).foregroundStyle(.secondary)
                        Text(message.text.isEmpty ? "Screenshot" : (message.text.components(separatedBy: .newlines).first ?? message.text))
                            .scaledFont(12)
                            .lineLimit(1)
                        if !message.files.isEmpty {
                            Label("\(message.files.count)", systemImage: SharedSymbols.photo)
                                .scaledFont(10)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if message.waitsForAnswer == true {
                            Text("Sent after you answer")
                                .scaledFont(10)
                                .foregroundStyle(.secondary)
                        }
                        Button { session.removeQueued(message.id) } label: {
                            Image(systemName: SharedSymbols.removeAttachment).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                        .help("Remove from queue")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(6)
            .chromeGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func capsuleButton(_ symbol: String, fill: Color, foreground: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: Self.capsuleWidth, height: Self.capsuleHeight)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help(help)
    }

    private var backendMenu: some View {
        Menu {
            ForEach(session.agents) { agent in
                Button { session.setAgent(agent) } label: {
                    if session.agent == agent { Label(agent.name, systemImage: SharedSymbols.allow) } else { Text(agent.name) }
                }
            }
        } label: {
            Text(session.agent.name)
        }
        .settingsValueMenu()
        .disabled(session.isRunning)
        .help("Agent that runs your request. Switching starts a new chat.")
    }

    private var modeMenu: some View {
        Menu {
            ForEach(session.modes) { mode in
                Button {
                    session.mode = mode.id
                } label: {
                    if session.mode == mode.id { Label(mode.name, systemImage: SharedSymbols.allow) } else { Text(mode.name) }
                }
                .help(mode.detail ?? "")
            }
        } label: {
            Text(session.modeName)
        }
        .settingsValueMenu()
        .help("The agent's own permission mode. It decides which calls ask first, and your pick is kept for this agent")
    }

    private var modelMenu: some View {
        let families = session.models.reduce(into: [(String, [ChatModel])]()) { groups, model in
            if let index = groups.firstIndex(where: { $0.0 == model.family }) {
                groups[index].1.append(model)
            } else {
                groups.append((model.family, [model]))
            }
        }
        return Menu {
            Button {
                session.model = nil
            } label: {
                if session.model == nil { Label("Default (agent setting)", systemImage: SharedSymbols.allow) } else { Text("Default (agent setting)") }
            }
            Divider()
            ForEach(families, id: \.0) { family, models in
                if models.count == 1, let only = models.first {
                    modelButton(only)
                } else {
                    Menu(family) { ForEach(models) { modelButton($0) } }
                }
            }
        } label: {
            Text(session.modelName)
        }
        .settingsValueMenu()
        .disabled(session.isRunning)
        .help("Model used for the next message")
    }

    /// The model for spoken messages: the same list as the chat model plus "Same as chat". An agent that lists no models cannot change
    /// model between turns, so the row says so instead of offering a choice that would do nothing.
    @ViewBuilder
    private var voiceModelMenu: some View {
        if session.canPickVoiceModel {
            Menu {
                Button {
                    session.voiceModel = nil
                } label: {
                    if session.voiceModel == nil { Label("Same as chat", systemImage: SharedSymbols.allow) } else { Text("Same as chat") }
                }
                Divider()
                ForEach(session.models) { model in
                    Button {
                        session.voiceModel = model.id
                    } label: {
                        if session.voiceModel == model.id { Label(model.name, systemImage: SharedSymbols.allow) } else { Text(model.name) }
                    }
                }
            } label: {
                Text(session.voiceModelName)
            }
            .settingsValueMenu()
            .disabled(session.isRunning)
            .help("Model used when you speak a message: voice mode, a voice note or dictation sent to the chat. A typed message uses the chat model")
        } else {
            Text("Not available for this agent")
                .scaledFont(13)
                .foregroundStyle(.tertiary)
                .help(ChatViewModel.voiceModelUnavailableReason)
        }
    }

    @ViewBuilder
    private func modelButton(_ model: ChatModel) -> some View {
        Button {
            session.model = model.id
        } label: {
            if session.model == model.id { Label(model.name, systemImage: SharedSymbols.allow) } else { Text(model.name) }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Attach files to your message"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        MacFileIntake.attach(panel.urls).forEach(session.attach)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = session.workspace
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { session.use(url) }
    }
}

// MARK: - Pieces

private let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .short
    return f
}()

/// The reply button shown beside a message's time while the pointer is over the row.
private struct ReplyButton: View {
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: SharedSymbols.reply).scaledFont(10)
        }
        .buttonStyle(.plain)
        .help("Reply")
        .accessibilityLabel("Reply")
        .accessibilityIdentifier("reply-button")
        .pointerCursor()
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }
}

/// Selection from another app waiting to go with the next send.
private struct SelectionContextChip: View {
    let selection: FrontSelection

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(selection.sourceLabel).scaledFont(11, weight: .semibold)
                if selection.hasText { Text(selection.text.prefix(300)).scaledFont(11.5).lineLimit(2).truncationMode(.tail) }
                if selection.trimmed {
                    Text("Trimmed").scaledFont(10).foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(Color.primary)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(6)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("selection-chip")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Selection from \(selection.sourceLabel)")
        .accessibilityValue({
            var value = String(selection.text.prefix(300))
            if selection.trimmed { value += ", trimmed" }
            return value
        }())
    }
}

/// The quoted original: sender and the first two lines. Tapping it jumps to the original message.
private struct ReplyQuote: View {
    let reply: ChatReply
    var onUser = false
    var tap: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5).fill(onUser ? Color.white.opacity(0.8) : Color.accentColor).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(reply.sender).scaledFont(11, weight: .semibold)
                // Only the start fits in two lines, and a quoted 60 KB paste should not be laid out in full.
                Text(reply.text.prefix(300)).scaledFont(11.5).lineLimit(2).truncationMode(.tail)
            }
            .foregroundStyle(onUser ? Color.white : Color.primary)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(6)
        .background((onUser ? Color.white.opacity(0.18) : Color.primary.opacity(0.07)), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { tap?() }
        .pointerCursor()
        .accessibilityIdentifier("reply-quote")
    }
}

/// Text selected in another app that went with a sent message: the source, then the first lines. Tap to expand a long one.
private struct SentSelectionQuote: View {
    let selection: FrontSelection
    @State private var expanded = false

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.8)).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(selection.sourceLabel).scaledFont(11, weight: .semibold)
                if selection.hasText {
                    Text(selection.text.prefix(expanded ? FrontSelection.limit : 300)).scaledFont(11.5)
                        .lineLimit(expanded ? nil : 3).truncationMode(.tail)
                }
                if selection.trimmed {
                    Text("Trimmed").scaledFont(10).opacity(0.8)
                }
            }
            .foregroundStyle(Color.white)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(6)
        .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .accessibilityIdentifier("sent-selection-quote")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Selection from \(selection.sourceLabel)")
    }
}

private struct UserBubble: View {
    let text: String
    let date: Date?
    var reply: ChatReply?
    var selection: FrontSelection?
    var highlighted = false
    var onReply: () -> Void = {}
    var onQuoteTap: () -> Void = {}
    var onAsk: () -> Void = {}
    var onCopy: () -> Void = {}
    var onCorrect: () -> Void = {}
    var onHoverChange: (Bool) -> Void = { _ in }
    /// Hover is per row, so moving the pointer re-renders this bubble and not the whole transcript.
    @State private var hovering = false
    /// Where the message came from when it was not typed in this chat, such as "telegram".
    var source: String?
    /// The paired device that sent it, for a message from an iPhone or another Mac.
    var sender: ChatSender?
    /// The model that answered this turn, when it was not the chat model.
    var answeredBy: String?
    var find: ChatFind.RowHighlight?
    /// The desktop helper heard this and handed it to the chat. The text is still the user's words.
    var fromHelper = false
    @ObservedObject private var paths = PathCache.shared
    @Environment(\.textScale) private var textScale
    /// Whether the user expanded this message. ChatView owns it, because a lazy row scrolled out of view
    /// loses its own @State and would collapse again. It is not persisted.
    var expanded = false
    var onToggleExpand: () -> Void = {}

    var body: some View {
        let preview = ChatMessageCollapse.preview(of: text)
        // A row with find matches shows the whole text, so the highlighted occurrences exist on screen.
        let showsAll = expanded || find != nil
        let fontSize = 13.5 * textScale
        VStack(alignment: .trailing, spacing: 3) {
            VStack(alignment: .leading, spacing: 6) {
                if let selection { SentSelectionQuote(selection: selection) }
                if let reply { ReplyQuote(reply: reply, onUser: true, tap: onQuoteTap) }
                let linked = FilePathLinks.link(AttributedString(showsAll ? text : (preview?.text ?? text)), underline: true)
                ChatFind.text(linked, segment: 0, find: find)
                    .font(.system(size: fontSize))
                    .linkCursor(linked, size: fontSize)
                    .foregroundStyle(.white)
                    .tint(.white)
                    .environment(\.openURL, OpenURLAction { FilePathLinks.handle($0) })
                    .textSelection(.enabled)
            }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor, in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16))
            // While find matches this row it shows the whole text, so there is nothing to toggle.
            if let preview, find == nil {
                Button {
                    onToggleExpand()
                } label: {
                    Text(expanded ? "Show less" : "Show more · \(preview.hiddenCharacters.formatted()) characters")
                        .scaledFont(11)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                ReplyButton(visible: hovering, action: onReply)
                if fromHelper {
                    Image(systemName: "cursorarrow.motionlines").scaledFont(9)
                    Text("From the desktop helper").scaledFont(10)
                }
                if source == ChatOrigin.telegramClient {
                    Image(systemName: SharedSymbols.sourceTelegram).scaledFont(9)
                    Text("Telegram").scaledFont(10)
                }
                if source == ChatOrigin.automationClient {
                    Image(systemName: SharedSymbols.sourceAutomation).scaledFont(9)
                    Text("Automation").scaledFont(10)
                }
                if source == ChatOrigin.jobClient {
                    Image(systemName: SharedSymbols.sourceJob).scaledFont(9)
                    Text("Background job").scaledFont(10)
                }
                if source == ChatOrigin.voiceClient {
                    Image(systemName: SharedSymbols.sourceVoice).scaledFont(9)
                    Text("Voice").scaledFont(10)
                }
                if source == ChatOrigin.dashboardClient {
                    Image(systemName: "square.grid.2x2").scaledFont(9)
                    Text("Dashboard").scaledFont(10)
                }
                if source == ChatOrigin.desktopClient {
                    Image(systemName: "cursorarrow.motionlines").scaledFont(9)
                    Text("Desktop agent").scaledFont(10)
                }
                if source == ChatOrigin.iosClient || source == ChatOrigin.macClient {
                    Image(systemName: ChatOrigin.badge(for: source, sender: sender)?.symbol ?? SharedSymbols.sourceIPhone).scaledFont(9)
                    Text(ChatOrigin.badge(for: source, sender: sender)?.label ?? "").scaledFont(10)
                }
                if let answeredBy { Text("Answered by \(answeredBy)").scaledFont(10) }
                if let date { Text(timeFormatter.string(from: date)).scaledFont(10) }
            }
            .foregroundStyle(.tertiary)
            .help(fromHelper ? "The desktop helper heard this and handed it to the chat. The words are yours, as transcribed."
                  : source == ChatOrigin.telegramClient ? "Sent from Telegram" : source == ChatOrigin.automationClient ? "Sent by an automation"
                  : source == ChatOrigin.jobClient ? "Sent to a background job" : source == ChatOrigin.voiceClient ? "Said in voice mode"
                  : source == ChatOrigin.dashboardClient ? "Sent by a dashboard"
                  : source == ChatOrigin.desktopClient ? "Asked by the desktop agent while it works on your Mac"
                  : ChatOrigin.badge(for: source, sender: sender)?.help ?? "")
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 50)
        .background { if highlighted { RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.18)) } }
        .contentShape(Rectangle())
        .onHover { hovering = $0; onHoverChange($0) }
        .contextMenu { RowMenu(onReply: onReply, onAsk: onAsk, onCopy: onCopy, onCorrect: onCorrect) }
    }
}

/// The right-click menu of a message. A custom menu replaces the system one, so Copy is here too.
struct RowMenu: View {
    let onReply: () -> Void
    let onAsk: () -> Void
    let onCopy: () -> Void
    var onCorrect: (() -> Void)?
    var speech: SpeakButton.State?

    var body: some View {
        Button("Reply", action: onReply)
        Button("Ask about selection", action: onAsk)
        Button("Copy", action: onCopy)
        if let onCorrect { Button("Correct a word...", action: onCorrect) }
        if let speech { Button(speech.speaking ? "Stop Reading" : "Read Aloud", action: speech.toggle) }
    }
}

/// Reads a reply aloud, in or out of voice mode. Stays visible while its reply is being read, so it can be stopped.
struct SpeakButton: View {
    struct State {
        var speaking: Bool
        var toggle: () -> Void
    }

    let state: State
    let hovering: Bool

    var body: some View {
        let visible = hovering || state.speaking
        let label = state.speaking ? "Stop reading" : "Read aloud"
        Button(action: state.toggle) {
            Image(systemName: state.speaking ? SharedSymbols.stopSpeaking : SharedSymbols.speak).scaledFont(10)
                .foregroundStyle(state.speaking ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("speak-button")
        .pointerCursor()
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }
}

private struct AssistantBubble: View {
    let text: String
    let date: Date?
    var highlighted = false
    var onReply: () -> Void = {}
    var onAsk: () -> Void = {}
    var onCopy: () -> Void = {}
    var onHoverChange: (Bool) -> Void = { _ in }
    var find: ChatFind.RowHighlight?
    /// Nil when no speech model is set.
    var speech: SpeakButton.State?
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            PetAvatar(size: 24)
            VStack(alignment: .leading, spacing: 3) {
                MarkdownView(text: text, find: find)
                    .scaledFont(13.5)
                    .padding(.top, 3)
                HStack(spacing: 4) {
                    if let date { Text(timeFormatter.string(from: date)).scaledFont(10) }
                    ReplyButton(visible: hovering, action: onReply)
                    if let speech { SpeakButton(state: speech, hovering: hovering) }
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 30)
        }
        .background { if highlighted { RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.18)) } }
        .contentShape(Rectangle())
        .onHover { hovering = $0; onHoverChange($0) }
        .contextMenu { RowMenu(onReply: onReply, onAsk: onAsk, onCopy: onCopy, speech: speech) }
    }
}

/// A run of consecutive tool steps, folded into one line ("Ran 3 commands, read 2 files ›") that expands on click.
/// While a step is still running, the line shows it with a spinner so you can see progress without expanding.
private struct ToolSteps: View {
    let items: [ChatItem]
    /// Highlights for the steps that hold a match, by item id.
    var finds: [(UUID, ChatFind.RowHighlight)] = []
    /// "Ran on <device name>" for a step that ran on another device than the session's own. Nil for the others.
    var ranOn: (ChatItem) -> String? = { _ in nil }
    @State private var expanded = false
    @Environment(\.textScale) private var textScale

    private var steps: [(id: UUID, summary: String, ok: Bool?, ranOn: String?)] {
        items.compactMap { item in
            if case .tool(let summary, let ok) = item.kind { return (item.id, summary, ok, ranOn(item)) }
            return nil
        }
    }

    var body: some View {
        ChatSystemRow(expanded: expanded, scale: textScale, label: Text(ChatMarkdown.inline(headerText)),
                      toggle: { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } },
                      icon: { ChatToolRunIcon(ChatToolSteps.state(steps.map { ($0.summary, $0.ok) })) },
                      detail: {
            ChatStepList(count: steps.count) { index in
                let step = steps[index]
                let hasCurrentMatch = finds.first(where: { $0.0 == step.id })?.1.current != nil
                ChatToolStepRow(
                    ok: step.ok,
                    preview: stepText(step, singleLine: true),
                    full: stepText(step, singleLine: false),
                    hasNewlines: step.summary.contains(where: \.isNewline),
                    ranOn: step.ranOn,
                    scale: textScale,
                    forceExpanded: hasCurrentMatch
                )
            }
        })
        .help(expanded ? "Hide steps" : "Show steps")
        .onReceive(NotificationCenter.default.publisher(for: ChatView.toggleToolRunsForTesting)) { _ in
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        }
        // The step holding the current match opens, so the highlight is visible. Collapsed steps still count.
        .onChange(of: finds.first { $0.1.current != nil }?.0) { _, id in
            if id != nil, !expanded { withAnimation(.easeInOut(duration: 0.15)) { expanded = true } }
        }
        // A lazy row scrolled to from far away is created with the match already current, so onChange never fires.
        .onAppear {
            if finds.contains(where: { $0.1.current != nil }) { expanded = true }
        }
    }

    private func stepText(_ step: (id: UUID, summary: String, ok: Bool?, ranOn: String?), singleLine: Bool) -> Text {
        let source = singleLine ? ChatToolSteps.singleLine(step.summary) : step.summary
        let rendered = ChatToolSteps.inline(source)
        guard let find = finds.first(where: { $0.0 == step.id })?.1 else { return Text(rendered) }
        return ChatFind.text(FilePathLinks.link(rendered), segment: 0, find: find)
    }

    /// The running step while one is in flight, otherwise a count per kind of step.
    private var headerText: String {
        ChatToolSteps.header(steps.map { ($0.summary, $0.ok) }, expanded: expanded)
    }
}

/// Shown while the agent works: the pet and three animated dots.
/// Nothing here ticks through SwiftUI every frame: a per-frame `TimelineView` re-ran layout of the whole
/// transcript on each tick, which pinned the main thread at 100% CPU in long chats. The dots animate in Core Animation.
struct TypingIndicator: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            PetAvatar(size: 24)
            PulsingDots()
                .frame(width: 30, height: 6)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Three dots that pulse in turn, animated by Core Animation so SwiftUI never re-evaluates for a frame.
struct PulsingDots: NSViewRepresentable {
    func makeNSView(context: Context) -> DotsView { DotsView() }
    func updateNSView(_ view: DotsView, context: Context) {}

    final class DotsView: NSView {
        static let cycle: CFTimeInterval = 1.3
        static let reducedMotionCycle: CFTimeInterval = 2.6
        static let animationKey = "pulse"

        private var dots: [CALayer] = []
        private var occlusionObserver: NSObjectProtocol?
        /// Tests set this to exercise the Reduce Motion path.
        var reduceMotionOverride: Bool?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for _ in 0..<3 {
                let dot = CALayer()
                dot.bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
                dot.cornerRadius = 3
                dot.backgroundColor = NSColor.secondaryLabelColor.cgColor
                dot.opacity = 0.35
                layer?.addSublayer(dot)
                dots.append(dot)
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit { if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) } }

        override var isFlipped: Bool { true }

        var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

        /// The opacity pulse for dot `index`, started at `layerTime` (the layer's own clock, not the global one).
        static func animation(index: Int, layerTime: CFTimeInterval, reduceMotion: Bool) -> CAKeyframeAnimation {
            let cycle = reduceMotion ? reducedMotionCycle : Self.cycle
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0.35, 1, 0.35]
            pulse.keyTimes = [0, 0.5, 1]
            pulse.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            pulse.duration = cycle
            pulse.beginTime = layerTime + cycle / 3 * Double(index)
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            return pulse
        }

        /// Removes any old animations and adds fresh ones, so a re-hosted view never has stale or doubled pulses.
        func installAnimations() {
            let start = CACurrentMediaTime()
            for (i, dot) in dots.enumerated() {
                dot.removeAnimation(forKey: Self.animationKey)
                let now = dot.convertTime(start, from: nil)
                dot.add(Self.animation(index: i, layerTime: now, reduceMotion: reduceMotion), forKey: Self.animationKey)
            }
        }

        private func removeAnimations() {
            dots.forEach { $0.removeAnimation(forKey: Self.animationKey) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            guard let window else { removeAnimations(); return }
            installAnimations()
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                // Safe: the observer was registered with queue: .main, so this closure already runs on the main thread.
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.occlusionState.contains(.visible) else { return }
                    self.installAnimations()
                }
            }
        }

        override func layout() {
            super.layout()
            for (i, dot) in dots.enumerated() { dot.position = CGPoint(x: 3 + 10 * CGFloat(i), y: bounds.midY) }
        }

        override func viewDidChangeEffectiveAppearance() {
            dots.forEach { $0.backgroundColor = NSColor.secondaryLabelColor.cgColor }
        }

        func dotAnimation(_ index: Int) -> CAAnimation? { dots[index].animation(forKey: Self.animationKey) }
    }
}

/// The values a transcript row draws from. `EquatableRow` skips the row's body while this is unchanged.
struct TranscriptRowKey: Equatable {
    var items: [ChatItem]
    var finds: [ChatFind.RowHighlight?]
    var ranOn: [String?] = []
    var highlighted = false
    var expanded = false
    var deviceOnline = false
    var voiceRetry = false
    var speaking: Bool?
    var problem: String?
}

/// A view that compares only `key`, so SwiftUI does not re-run `content` when the rest of the transcript changes.
/// `content` holds the action closures, which differ on every render and so cannot be part of the comparison.
struct EquatableRow<Content: View>: View, Equatable {
    let key: TranscriptRowKey
    let content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}

/// Consecutive tool steps are shown together as one activity block.
enum TranscriptGroup {
    case item(ChatItem)
    case tools([ChatItem])

    var items: [ChatItem] {
        switch self {
        case .item(let item): return [item]
        case .tools(let items): return items
        }
    }

    var id: UUID {
        switch self {
        case .item(let item): return item.id
        case .tools(let items): return items[0].id
        }
    }

    static func make(_ items: ArraySlice<ChatItem>) -> [TranscriptGroup] {
        ChatToolRuns.split(items, isTool: { if case .tool = $0.kind { return true } else { return false } },
                           skip: { $0.isMetaOnly || ChatWidgetPresentation.hidesTool($0) }).map { run in
            run.isTool ? .tools(run.items) : .item(run.items[0])
        }
    }
}

/// Decoded attachment images, so a re-render of the transcript does not read and decode every file again.
enum ThumbnailCache {
    /// A plain map rather than `NSCache`, which the system may empty at any time, so a file is decoded once until the map
    /// is full (then it starts again). At most `capacity` images of at most 640 px are kept.
    private static let capacity = 64
    private static let lock = NSLock()
    nonisolated(unsafe) private static var images: [String: NSImage] = [:]
    /// How many times a file was actually decoded; tests read it.
    nonisolated(unsafe) static var decodeCount = 0

    /// Decodes at most 640 px on the long side, so a full-resolution screenshot does not stay in memory.
    private static func decode(_ path: String) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOfFile: path) // not a bitmap ImageIO can thumbnail, such as a PDF
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func image(at path: String) -> NSImage? {
        lock.lock()
        let cached = images[path]
        lock.unlock()
        if let cached { return cached }
        guard let image = decode(path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        decodeCount += 1
        if images.count >= capacity { images.removeAll() }
        images[path] = image
        return image
    }
}

struct Thumbnail: View {
    let path: String
    let height: CGFloat

    var body: some View {
        if let image = ThumbnailCache.image(at: path) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                .pointerCursor()
                .help("Open screenshot")
        } else {
            // Not an image: show the file's own icon and name, like a Finder attachment.
            let url = URL(fileURLWithPath: path)
            HStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable()
                    .frame(width: min(height - 12, 32), height: min(height - 12, 32))
                Text(url.lastPathComponent)
                    .scaledFont(11.5)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .frame(height: min(height, 48))
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
            .onTapGesture { NSWorkspace.shared.open(url) }
            .pointerCursor()
            .help("Open \(url.lastPathComponent)")
        }
    }
}

/// The pet's first idle frame, cropped to the face, used as the chat avatar.
struct PetAvatar: View {
    let size: CGFloat
    /// Set by a chat window of an agent other than agent 1, so its messages carry its own pet.
    @Environment(\.petAvatar) private var override
    @ObservedObject private var config = SettingsAPI.live
    @MainActor private static var cache: (sprite: String?, image: NSImage?)?

    @MainActor private static func image(sprite: String?) -> NSImage? {
        if let cache, cache.sprite == sprite { return cache.image }
        var image: NSImage?
        if let frame = Atlas.loadDefault(sprite: sprite)?.rows.first?.first,
           let face = Atlas.detachedCopy(of: frame, cropping: CGRect(x: 34, y: 36, width: 124, height: 112)) {
            image = NSImage(cgImage: face, size: NSSize(width: 124, height: 112))
        }
        cache = (sprite, image)
        return image
    }

    var body: some View {
        Group {
            if let image = Self.image(sprite: override.map(\.path) ?? config.config.pet.sprite) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: SharedSymbols.pet).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(Color.primary.opacity(0.06), in: Circle())
        .clipShape(Circle())
    }
}

private struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
}

/// Re-renders `content` when the draft changes, so the composer follows each keystroke while `ChatView` does not: its transcript
/// lays out every message, which in a long chat takes longer than a keystroke may.
private struct DraftObserver<Content: View>: View {
    @ObservedObject var draft: ChatDraft
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}

private struct Keycap: View {
    let text: String
    var body: some View {
        Text(text)
            .scaledFont(9.5, weight: .medium, design: .rounded)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// One row of the project picker: tinted icon tile, title, optional path, chevron, hover highlight.
private struct PickerRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let subtitle: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).scaledFont(13, weight: .medium).foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle).scaledFont(10.5).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: SharedSymbols.chevron)
                    .scaledFont(10, weight: .semibold)
                    .foregroundStyle(.tertiary)
                    .opacity(hovering ? 1 : 0.5)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(hovering ? Color.primary.opacity(0.06) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { hovering = $0 }
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

private struct SettingsRow<Content: View>: View {
    let title: String
    let last: Bool
    let content: Content

    init(_ title: String, last: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.last = last
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).scaledFont(13)
                Spacer(minLength: 12)
                content
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            if !last { Hairline().padding(.horizontal, 12) }
        }
    }
}

private extension View {
    /// A menu that reads as the row's value: secondary text with a small chevron, aligned right.
    func settingsValueMenu() -> some View {
        self.menuStyle(.borderlessButton)
            .fixedSize()
            .scaledFont(13)
            .foregroundStyle(.secondary)
    }
}

/// The command list above the input while the input starts with `/`.
private struct SlashPopup: View {
    let commands: [SlashCommand]
    let selection: Int
    let pick: (SlashCommand) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                        Button { pick(command) } label: {
                            HStack(spacing: 8) {
                                Text("/\(command.name)").scaledFont(12.5, weight: .medium, design: .monospaced)
                                if let hint = command.hint {
                                    Text(hint).scaledFont(11.5).foregroundStyle(.tertiary)
                                }
                                Text(command.detail).scaledFont(11.5).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(index == selection ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                        .id(command.id)
                    }
                }
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selection) { _, new in
                if commands.indices.contains(new) { proxy.scrollTo(commands[new].id) }
            }
        }
        .padding(6)
        .chromeGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }
}

/// An approval option button. Allow kinds are filled, reject kinds are outlined in red, and any other kind the agent defines
/// (plan approval, say) looks like a plain button with the agent's own label.
private struct ApprovalOptionStyle: ButtonStyle {
    let kind: String
    let first: Bool

    func makeBody(configuration: Configuration) -> some View {
        let reject = kind.hasPrefix("reject")
        let allow = kind.hasPrefix("allow")
        configuration.label
            .scaledFont(12.5, weight: first ? .semibold : .regular)
            .foregroundStyle(allow && kind == "allow_once" ? Color.white : reject ? Color.red : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(allow && kind == "allow_once" ? Color.accentColor : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Command-Return picks the agent's allow-once option, as it did for the old Allow button.
private struct AllowShortcut: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active { content.catalogShortcut("chat.allow") } else { content }
    }
}

/// The sprite sheet an agent's chat window draws its avatar from. Nil in agent 1's window, which follows the pet set in Settings.
struct AvatarSprite: Equatable {
    var path: String?
}

private struct PetAvatarKey: EnvironmentKey {
    static let defaultValue: AvatarSprite? = nil
}

extension EnvironmentValues {
    var petAvatar: AvatarSprite? {
        get { self[PetAvatarKey.self] }
        set { self[PetAvatarKey.self] = newValue }
    }
}
