import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import IronPetKit
import IronPetMacServer
import SwiftUI

/// The floating panel that is on screen for the whole time ironpet records a meeting. It does not take focus, so the
/// call app keeps the keyboard, and it has no close button while recording.
final class MeetingPanel: NSPanel {
    private static let width: CGFloat = 340
    private let host: NSHostingController<MeetingView>

    init(controller: MeetingsAPI) {
        host = NSHostingController(rootView: MeetingView(controller: controller, embedded: false))
        super.init(contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 260),
                   styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        backgroundColor = .windowBackgroundColor
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        OwnWindowRegistry.shared.register(self, name: DesktopOwnWindows.label, role: .covering)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = true
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host
        setContentSize(CGSize(width: Self.width, height: 260))
    }

    override var canBecomeKey: Bool { true }

    /// Esc must not hide a panel that tells people they are being recorded.
    override func cancelOperation(_ sender: Any?) {}

    /// Shows the panel next to the pet. If it is already up, it only follows its new height, so a panel the user
    /// moved stays where they put it.
    func present(near pet: CGRect) {
        if !isVisible {
            let size = fittingSize
            let screen = NSScreen.screens.first { $0.frame.intersects(pet) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            var origin = CGPoint(x: pet.midX - size.width / 2, y: pet.maxY + 8)
            if origin.y + size.height > screen.maxY { origin.y = pet.minY - size.height - 8 }
            origin.x = min(max(origin.x, screen.minX + 8), screen.maxX - size.width - 8)
            origin.y = min(max(origin.y, screen.minY + 8), screen.maxY - size.height - 8)
            setFrame(CGRect(origin: origin, size: size), display: true)
        }
        orderFrontRegardless()
        // SwiftUI reports its new height a moment after the phase changes.
        DispatchQueue.main.async { [weak self] in self?.refit() }
    }

    func dismiss() {
        orderOut(nil)
    }

    private var fittingSize: CGSize {
        CGSize(width: Self.width, height: max(host.preferredContentSize.height, 120))
    }

    /// Resizes to the content, keeping the top edge where it is.
    private func refit() {
        let size = fittingSize
        guard isVisible, abs(frame.height - size.height) > 0.5 else { return }
        setFrame(CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }
}

struct MeetingView: View {
    @ObservedObject var controller: MeetingsAPI
    /// In the pet's bubble, which supplies the padding, width and background.
    var embedded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// What is typed in the note field and not sent yet.
    @State private var draft: String
    /// The text of `notes.md`, read again when a note is added or the notes change elsewhere.
    @State private var notesText = ""
    @State private var expanded: Bool
    @FocusState private var notesFocused: Bool

    /// `expanded` and `draft` are the view's own state. Previews set them to render the expanded timeline and a note being typed.
    init(controller: MeetingsAPI, embedded: Bool = false, expanded: Bool = false, draft: String = "") {
        self.controller = controller
        self.embedded = embedded
        _expanded = State(initialValue: expanded)
        _draft = State(initialValue: draft)
    }

    var body: some View {
        if embedded { content } else { content.padding(16).frame(width: 340, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea(.container, edges: .top)
            .fixedSize(horizontal: false, vertical: true) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch controller.phase {
            case .idle: EmptyView()
            case .choosing: picker
            case .recording: recording
            case .finishing: progress("Transcribing remaining audio…")
            case .summarizing: progress("Summarizing…")
            case .done: done
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { notesText = controller.recordingNotes }
        // The meeting's page or another device may have changed the notes, and a new recording starts empty.
        .onChange(of: controller.notesRevision) { notesText = controller.recordingNotes }
        .onChange(of: controller.recordingFolder) { notesText = controller.recordingNotes; draft = "" }
    }

    /// One line. Return or the arrow adds it to the notes with the time of day, and the timeline shows it.
    private var notesField: some View {
        HStack(spacing: 6) {
            TextField("Add a note", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($notesFocused)
                .onSubmit(sendNote)
                .accessibilityLabel("Meeting note")
            Button(action: sendNote) {
                Image(systemName: "arrow.up").font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
                    .foregroundStyle(canSend ? Color.white : Color.secondary)
                    .background(Circle().fill(canSend ? Color.accentColor : Color.primary.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Add note")
        }
        .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 5)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(notesFocused ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: notesFocused ? 1.5 : 1))
        // AppKit hands a new window's first text field the keyboard. Only a click may do that here.
        .onAppear { DispatchQueue.main.async { notesFocused = false } }
    }

    private var canSend: Bool { MeetingNotes.canSend(draft) }

    private func sendNote() {
        guard canSend else { return }
        controller.addRecordingNote(draft, in: controller.recordingFolder)
        draft = ""
        notesText = controller.recordingNotes
    }

    // MARK: Picker

    private var picker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meeting transcript").font(.system(size: 13, weight: .semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text("Record audio from").font(.caption).foregroundStyle(.secondary)
                Picker("Record audio from", selection: $controller.choice) {
                    ForEach(controller.apps) { app in Text(app.name).tag(AudioChoice.app(app)) }
                    if !controller.apps.isEmpty { Divider() }
                    Text("All system audio").tag(AudioChoice.allSystemAudio)
                    Divider()
                    Text(AudioChoice.room.name).tag(AudioChoice.room)
                }
                .labelsHidden()
                .disabled(controller.isStarting)
                .accessibilityLabel("App to record")
            }
            Text(controller.choice == .room
                 ? "Room records only your microphone, like a voice recorder, and tells the speakers apart by voice. The audio goes to the server from Settings → Voice."
                 : "Your microphone is recorded as Me and this audio as Them. Both go to the server from Settings → Voice. ironpet's own sound is left out.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(controller.choice == .room
                 ? "Tell everyone in the room. Recording people without consent is illegal in many places."
                 : "Tell everyone on the call. Recording people without consent is illegal in many places.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let notice = controller.notice {
                Text(notice).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if controller.isStarting {
                    ProgressView().controlSize(.small)
                    Text("Opening microphone…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { controller.dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start recording") { controller.start() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isStarting)
            }
        }
    }

    // MARK: Recording

    private var recording: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RecordingDot(reduceMotion: reduceMotion)
                Text(controller.appName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Button { controller.confirmEnd() } label: {
                    Image(systemName: SharedSymbols.deny).font(.system(size: 11, weight: .bold)).frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("End the recording")
                .accessibilityLabel("End recording")
            }
            .accessibilityElement(children: .contain)
            levelRow
            timelineBox
            notesField
            if let notice = controller.notice {
                Text(notice).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// One meter for both tracks, with the timer on top of its faded right end.
    private var levelRow: some View {
        LevelBars(levels: controller.isRoom ? [controller.myLevels] : [controller.myLevels, controller.theirLevels], reduceMotion: reduceMotion)
            .frame(height: 20)
            .overlay(alignment: .trailing) { Elapsed(since: controller.startedAt) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio level")
    }

    private var entries: [MeetingTimelineEntry] {
        MeetingTimeline.entries(lines: controller.lines, notes: notesText,
                                startOfDay: MeetingTimeline.secondsOfDay(controller.startedAt ?? Date()))
    }

    private var timelineBox: some View {
        let entries = entries
        return ZStack(alignment: .topTrailing) {
            if expanded {
                expandedTimeline(entries)
            } else {
                compactEntry(entries)
            }
            Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22)
                    .background(expanded ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(expanded ? "Show the newest entry only" : "Show the timeline")
            .accessibilityLabel(expanded ? "Collapse timeline" : "Expand timeline")
            .padding(expanded ? 4 : 0)
        }
        .padding(expanded ? 0 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func compactEntry(_ entries: [MeetingTimelineEntry]) -> some View {
        Group {
            switch MeetingTimeline.compact(entries) {
            case .turn(let label, _, let text)?:
                (Text(label + ": ").fontWeight(.semibold).foregroundColor(.secondary) + Text(text))
            case .note(let start, let text)?:
                (Text("Note \(MeetingTimeline.format(start)): ").fontWeight(.semibold).foregroundColor(.accentColor) + Text(text))
            case nil:
                Text("Transcript lines appear here as each chunk finishes.").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 12))
        .lineLimit(2)
        .multilineTextAlignment(.leading)
        .padding(.trailing, 26)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func expandedTimeline(_ entries: [MeetingTimelineEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if entries.isEmpty {
                        Text("Transcript lines appear here as each chunk finishes.").font(.system(size: 12)).foregroundStyle(.tertiary)
                    }
                    ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                        timelineEntry(entry).id(index)
                    }
                    if controller.counts.waiting > 0 {
                        Text("transcribing…").font(.system(size: 12).italic()).foregroundStyle(.tertiary).id("waiting")
                    }
                }
                .padding(8)
                .padding(.trailing, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { scrollToEnd(proxy, entries.count) }
            .onChange(of: entries.count) { scrollToEnd(proxy, entries.count) }
            .onChange(of: controller.counts.waiting) { scrollToEnd(proxy, entries.count) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, _ count: Int) {
        guard count > 0 else { return }
        if controller.counts.waiting > 0 { proxy.scrollTo("waiting", anchor: .bottom) } else { proxy.scrollTo(count - 1, anchor: .bottom) }
    }

    @ViewBuilder private func timelineEntry(_ entry: MeetingTimelineEntry) -> some View {
        switch entry {
        case .turn(let label, let start, let text):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text(MeetingTimeline.format(start)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
        case .note(let start, let text):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Note").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor)
                    Text(MeetingTimeline.format(start)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .leading) { Rectangle().fill(Color.accentColor).frame(width: 3) }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder private var chunkStatus: some View {
        let counts = controller.counts
        if counts.waiting > 0 || counts.failed > 0 {
            Text(statusText(counts)).font(.caption).foregroundStyle(.orange)
        }
    }

    private func statusText(_ counts: (done: Int, waiting: Int, failed: Int)) -> String {
        var parts: [String] = []
        if counts.waiting > 0 { parts.append("\(counts.waiting) chunk\(counts.waiting == 1 ? "" : "s") waiting") }
        if counts.failed > 0 { parts.append("\(counts.failed) failed") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private var lines: some View {
        let recent = controller.recentLines
        if recent.isEmpty {
            Text("Transcript lines appear here as each chunk finishes.")
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(recent.enumerated()), id: \.offset) { _, line in
                    (Text(line.label + ": ").fontWeight(.medium).foregroundColor(line.track == .me ? .accentColor : .secondary)
                        + Text(line.text))
                        .font(.system(size: 11))
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: After stop

    private func progress(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text).font(.system(size: 13, weight: .semibold))
            }
            chunkStatus
            lines
            // The summary is not asked for yet while the last chunks are transcribed.
            if controller.phase == .finishing { notesField }
            HStack {
                if controller.phase == .finishing { Button("Cancel") { controller.confirmDiscard() } }
                Spacer()
            }
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: SharedSymbols.done).foregroundStyle(.green)
                Text("Meeting saved").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { controller.dismiss() } label: { Image(systemName: SharedSymbols.deny) }
                    .buttonStyle(.borderless).help("Close")
            }
            Text(controller.appName + " · " + controller.folderLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if controller.counts.failed > 0 {
                HStack {
                    Text("\(controller.counts.failed) chunk\(controller.counts.failed == 1 ? "" : "s") could not be transcribed.")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") { controller.retryFailed() }.controlSize(.small)
                }
            }
            switch controller.summaryState {
            case .failed(let message):
                Text("Summary failed: \(message)").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            default:
                EmptyView()
            }
            lines
            if controller.hasSpeakersToName {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "person.wave.2.fill").foregroundStyle(.secondary)
                    Text("New voices have been found in the meeting transcript.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Label speaker voices") { controller.labelSpeakers() }.controlSize(.small)
                }
                .padding(8)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 8) {
                Button("Open transcript") { controller.openTranscript() }
                if case .ready = controller.summaryState { Button("Open summary") { controller.openSummary() } }
                Button("Open in chat") { controller.openInChat() }
            }
            .controlSize(.small)
        }
    }
}

/// The plain text field for a meeting's notes, in the recording bubble and on the meeting's page. It never takes the focus by
/// itself, so the call app keeps the keyboard until the user clicks it.
struct MeetingNotesEditor: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    var size: CGFloat = 12

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: size))
            .focused(focused)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 3)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Notes. The summary is built around them.")
                        .font(.system(size: size)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Meeting notes")
    }
}

/// `12:34`, or `1:02:03` after an hour.
private struct Elapsed: View {
    let since: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            Text(MeetingTimeline.format(Int(max(0, context.date.timeIntervalSince(since ?? context.date)))))
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
    }
}

/// A red dot that pulses. With Reduce Motion on it stays solid.
private struct RecordingDot: View {
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : nil)) { context in
            let phase = reduceMotion ? 1 : 0.65 + 0.35 * (0.5 + 0.5 * sin(context.date.timeIntervalSinceReferenceDate * 3))
            Circle().fill(Color.red).frame(width: 9, height: 9).opacity(phase)
        }
        .accessibilityHidden(true)
    }
}

/// Small scrolling bars, drawn from the level buffers on the display's own timeline. With two buffers each bar is the louder of them.
private struct LevelBars: View {
    let levels: [LevelBuffer]
    let reduceMotion: Bool

    private static let barWidth: CGFloat = 2.5
    private static let gap: CGFloat = 2

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : nil)) { timeline in
            Canvas { context, size in
                // Reading the timeline's date makes SwiftUI redraw on every tick.
                _ = timeline.date
                let pitch = Self.barWidth + Self.gap
                let count = Int(size.width / pitch) + 2
                let recent = levels.map { $0.recent(count) }
                let phase = recent.first?.phase ?? 0
                let bars = (0..<count).map { index in recent.map { $0.bars[index] }.max() ?? 0 }
                let shift = reduceMotion ? 0 : CGFloat(phase) * pitch
                for (index, level) in bars.enumerated() {
                    let x = size.width - CGFloat(bars.count - index) * pitch - shift + pitch
                    guard x > -pitch, x < size.width else { continue }
                    let height = max(Self.barWidth, CGFloat(level) * size.height)
                    let rect = CGRect(x: x, y: (size.height - height) / 2, width: Self.barWidth, height: height)
                    // Opaque on the left half, fading to 15% under the timer at the right edge.
                    let fade = min(1, max(0.15, (size.width - x) / (size.width * 0.5)))
                    context.fill(Path(roundedRect: rect, cornerRadius: Self.barWidth / 2),
                                 with: .color(.accentColor.opacity(fade)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
