import IronPetKit
import SwiftUI

/// Meetings on a phone that runs on its own. Recording uses the microphone; the transcript, speaker labels and summary are made here.
@MainActor @Observable
final class StandaloneMeetingsModel {
    private(set) var meetings: [LocalMeeting] = []
    private(set) var waiting = 0
    private(set) var processing = false
    let recorder: MeetingRecorder
    @ObservationIgnored private let agent: StandaloneAgentModel
    @ObservationIgnored private var draining = false

    init(agent: StandaloneAgentModel, recorder: MeetingRecorder? = nil) {
        self.agent = agent
        self.recorder = recorder ?? agent.meetingRecorder
        reload()
        // Each finished chunk is processed while the recording goes on, and what is left runs when the user stops.
        self.recorder.onChunk = { [weak self] in self?.process() }
    }

    func reload() {
        meetings = agent.meetings.meetings()
        waiting = agent.recordings.pending.count
    }

    enum Gate: Equatable { case busy, waitingForModel, run }

    /// Whether `process()` may start a run. A run in progress is busy. A missing model means no run can happen while the app runs.
    nonisolated static func gate(draining: Bool, ready: Bool) -> Gate {
        if draining { return .busy }
        return ready ? .run : .waitingForModel
    }

    /// Whether another run starts right after a drain. When it does not, the activity of a stopped recording ends.
    nonisolated static func followUpRuns(ready: Bool, pending: Bool, isRecording: Bool) -> Bool { ready && pending && !isRecording }

    /// Runs the waiting chunks through the speech models. Only one run goes at a time.
    func process() {
        let ready = agent.speech.transcriptionReady || !agent.processesMeetingsHere
        switch Self.gate(draining: draining, ready: ready) {
        case .busy:
            reload()
            return
        case .waitingForModel:
            // Nothing more happens while the app runs, so the activity of a stopped recording ends as queued.
            recorder.drained()
            reload()
            return
        case .run:
            break
        }
        draining = true
        processing = true
        let recorder = recorder
        let processor = MeetingProcessingReport(transport: agent.meetingProcessor(), place: .phone) { [weak recorder] id, stage, final in
            Task { @MainActor in recorder?.processing(id, stage, final: final) }
        }
        Task {
            await agent.recordings.drain(using: processor)
            draining = false
            processing = false
            reload()
            // A chunk that arrived during the run waits for the next one. Only when none starts does the activity end, so it stays up between two runs.
            if Self.followUpRuns(ready: ready, pending: !agent.recordings.pending.isEmpty, isRecording: recorder.isRecording) { process() } else { recorder.drained() }
        }
    }

    func rename(_ meeting: LocalMeeting, speaker: Int, to name: String) {
        agent.meetingProcessor().rename(meeting: meeting.id, speaker: speaker, to: name)
        reload()
    }

    func saveNotes(_ id: String, _ notes: String) {
        agent.meetings.setNotes(id: id, notes)
        reload()
    }

    func delete(_ meeting: LocalMeeting) {
        if let ref = meeting.ref { agent.meetingAudio.remove(ref: ref) }
        agent.meetings.delete(id: meeting.id)
        reload()
    }

    /// The audio file of a meeting if it is here. For a meeting another device recorded that has none, the notice names that device
    /// (`device`). A meeting this phone recorded before audio was kept has nothing to wait for.
    func audioState(_ meeting: LocalMeeting, device: String?) -> MeetingAudioState {
        guard let ref = meeting.ref else { return .none }
        if agent.meetingAudio.hasAudio(ref: ref) { return .ready(agent.meetingAudio.url(ref: ref)) }
        if agent.meetingAudio.wasRemoved(ref: ref) { return .removed }
        if meeting.recorder == agent.database.nodeID || meeting.recorder == nil { return .none }
        // Audio older than the limit is not fetched, so the notice must not promise it.
        if agent.database.keepRecordings.expired(startedAt: meeting.startedAt, now: Date()) { return .removed }
        return .waiting(device: device ?? "the recording device")
    }

    var needsModel: Bool { agent.processesMeetingsHere && !agent.speech.transcriptionReady && (waiting > 0 || recorder.isRecording) }
}

/// The device that recorded a meeting, as the phone's chat history shows the device of a session. This phone for a meeting it recorded.
func meetingDevice(_ meeting: LocalMeeting, _ devices: PhoneSessionDevices?) -> RemoteDeviceLabel? {
    devices.map { $0.device(meeting.recorder).label }
}

struct StandaloneMeetingsView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    @State private var devices: PhoneSessionDevices?
    private var model: StandaloneMeetingsModel { agent.meetingsModel }

    var body: some View {
        List {
            Section {
                recordButton
                if model.recorder.currentID != nil {
                    @Bindable var recorder = model.recorder
                    TextField("Notes. The summary is built around them.", text: $recorder.notes, axis: .vertical)
                        .lineLimit(3...8)
                        .accessibilityIdentifier("meeting-recording-notes")
                }
                if let message = model.recorder.message { Text(message).font(.footnote).foregroundStyle(.orange) }
                if model.needsModel {
                    Text("Download the speech model in Settings, Voice to turn recordings into transcripts. They wait here until then.")
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("meetings-needs-model")
                } else if model.processing || model.waiting > 0 {
                    Label("Making the transcript", systemImage: "waveform").font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("meetings-processing")
                }
                if !agent.speech.speakerLabelsReady {
                    Text("Download Speaker labels in Settings, Voice to tell voices apart.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Meetings") {
                if model.meetings.isEmpty {
                    Text("Nothing recorded yet.").foregroundStyle(.secondary)
                }
                ForEach(model.meetings) { meeting in
                    NavigationLink {
                        StandaloneMeetingDetail(model: model, meetingID: meeting.id, devices: devices)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meeting.title ?? meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                            if meeting.title != nil {
                                Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                            }
                            if let device = meetingDevice(meeting, devices) { SessionCaption(device: device, parts: []) }
                            Text(meeting.summary.map { String($0.prefix(90)) } ?? meeting.summaryError ?? waitingText(meeting)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                .accessibilityIdentifier(meeting.isWaiting ? "meeting-waiting" : "meeting-preview")
                        }
                    }
                }
                .onDelete { offsets in offsets.map { model.meetings[$0] }.forEach(model.delete) }
            }
        }
        .navigationTitle("Meetings")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .onAppear { model.reload(); model.process(); devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current) }
        .onChange(of: sync.revision) { model.reload(); devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current) }
        .accessibilityIdentifier("standalone-meetings")
    }

    /// A meeting the phone recorded and the host has not processed yet says which Mac it waits for, and whether that Mac is reachable.
    private func waitingText(_ meeting: LocalMeeting) -> String {
        guard meeting.isWaiting, let devices, let node = agent.database.jobHostNode else { return "" }
        let host = devices.device(node)
        return MeetingProcessingSetting.waitingNotice(hostName: host.name, reachable: host.state == .reachable)
    }

    private var recordButton: some View {
        Button {
            if model.recorder.isRecording { model.recorder.stop() } else { model.recorder.start() }
        } label: {
            Label(model.recorder.isRecording ? "Stop recording" : "Record a meeting", systemImage: model.recorder.isRecording ? "stop.circle.fill" : "record.circle")
                .foregroundStyle(model.recorder.isRecording ? .red : .accentColor)
        }
        .accessibilityIdentifier("standalone-record")
    }
}

struct StandaloneMeetingDetail: View {
    let model: StandaloneMeetingsModel
    let meetingID: String
    var devices: PhoneSessionDevices?
    @State private var naming: LocalMeeting.Speaker?
    @State private var name = ""
    @State private var notes = ""
    /// The text typed and not saved yet. It is saved once typing pauses, and when the page or the app goes away.
    @State private var unsaved: String?
    @Environment(\.scenePhase) private var scenePhase

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var meeting: LocalMeeting? { model.meetings.first { $0.id == meetingID } }

    var body: some View {
        List {
            if let meeting {
                if let title = meeting.title {
                    Section { Text(title).font(.headline).accessibilityIdentifier("meeting-title") }
                }
                if let device = meetingDevice(meeting, devices) {
                    Section("Recorded on") {
                        Label(device.name, systemImage: device.symbol).accessibilityIdentifier("meeting-device-\(device.name)")
                    }
                }
                MeetingAudioSection(state: model.audioState(meeting, device: meetingDevice(meeting, devices)?.name),
                                    deviceSymbol: meetingDevice(meeting, devices)?.symbol)
                Section("Notes") {
                    TextField("What mattered to you", text: Binding(get: { notes }, set: { notes = $0; unsaved = $0 }), axis: .vertical)
                        .lineLimit(2...12)
                        .accessibilityIdentifier("meeting-notes")
                }
                Section("Summary") {
                    Text(meeting.summary ?? meeting.summaryError ?? "No summary.").accessibilityIdentifier("meeting-summary")
                }
                if !meeting.speakers.isEmpty {
                    Section("Speakers") {
                        ForEach(meeting.speakers) { speaker in
                            Button { name = speaker.name ?? ""; naming = speaker } label: {
                                HStack { Text(speaker.label); Spacer(); Image(systemName: "pencil").foregroundStyle(.secondary) }
                            }.foregroundStyle(.primary)
                        }
                    }
                }
                if meeting.lines.isEmpty, let text = meeting.syncedTranscript {
                    // A meeting another device recorded has its transcript as text, and no audio here to play.
                    Section("Transcript") { Text(text).accessibilityIdentifier("meeting-synced-transcript") }
                }
                if !meeting.lines.isEmpty {
                    Section("Transcript") {
                        ForEach(Array(meeting.lines.enumerated()), id: \.offset) { _, line in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(line.speaker), \(Self.clock(line.start))").font(.caption).foregroundStyle(.secondary)
                                Text(line.text)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { notes = meeting?.notes ?? "" }
        // Notes another device typed arrive by sync. Text being typed here is newer.
        .onChange(of: meeting?.notes) { _, new in if unsaved == nil { notes = new ?? "" } }
        .task(id: unsaved) {
            guard unsaved != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { flushNotes() }
        }
        .onDisappear { flushNotes() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { flushNotes() } }
        .alert("Who is this?", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $name)
            Button("Save") {
                if let meeting, let naming { model.rename(meeting, speaker: naming.id, to: name) }
                naming = nil
            }
            Button("Cancel", role: .cancel) { naming = nil }
        } message: { Text("The phone remembers this voice and labels it in later meetings.") }
    }

    private func flushNotes() {
        guard let text = unsaved else { return }
        unsaved = nil
        model.saveNotes(meetingID, text)
    }
}
