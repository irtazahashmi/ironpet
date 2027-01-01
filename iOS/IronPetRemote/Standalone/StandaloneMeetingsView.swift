import IronPetKit
import SwiftUI

/// What a recording or meeting says while the server has not given its transcript yet. A chat voice note says the same.
enum WaitingToTranscribe {
    static let text = "Waiting to transcribe"
}

/// Meetings on the paired phone. Recording uses the microphone and keeps the audio on the phone. The audio goes to the server whenever it
/// answers, and the server's transcript and summary come back through sync.
@MainActor @Observable
final class StandaloneMeetingsModel {
    private(set) var meetings: [CachedMeeting] = []
    /// Recordings that wait for the server to transcribe: the ones whose audio is still on the phone, and the ones the server has the
    /// audio of and has not sent a meeting for yet. A running recording is not listed.
    private(set) var waitingRecordings: [PendingRecording] = []
    /// Recordings the server refused, with its words, until the person dismisses them.
    private(set) var failedRecordings: [PendingRecording] = []
    let recorder: MeetingRecorder
    @ObservationIgnored private let agent: StandaloneAgentModel
    @ObservationIgnored private var lastPending: [PendingRecording] = []
    /// Recordings the server accepted in full during this launch. A row stays for each until the meeting it makes arrives by sync, so the
    /// recording does not vanish between the upload and the transcript.
    @ObservationIgnored private var uploaded: [PendingRecording] = []

    init(agent: StandaloneAgentModel, recorder: MeetingRecorder? = nil) {
        self.agent = agent
        self.recorder = recorder ?? agent.meetingRecorder
        lastPending = agent.recordings.pending
        reload()
    }

    /// Sends each finished chunk to the server while the recording goes on, and shows what the sending changed. The upload model runs
    /// once a paired server exists, so this is called when the tabs start.
    func attach(_ uploads: MeetingUploadsModel) {
        recorder.onChunk = { [weak self, weak uploads] in
            uploads?.kick()
            self?.reload()
        }
        uploads.onDrained = { [weak self, weak recorder] in
            recorder?.drained()
            self?.reload()
        }
    }

    func reload() {
        meetings = agent.meetings.meetings()
        let pending = agent.recordings.pending
        // A recording that left the queue with all its chunks was sent and completed. One that left with a failure was dismissed.
        for gone in lastPending where gone.failure == nil && gone.stopped && gone.chunkCount > 0 && !pending.contains(where: { $0.id == gone.id }) {
            uploaded.append(gone)
        }
        lastPending = pending
        // The server's meeting starts when the recording did, so the pulled meeting takes the place of the waiting row.
        uploaded.removeAll { recording in meetings.contains { abs($0.startedAt.timeIntervalSince(recording.startedAt)) < 2 } }
        waitingRecordings = (pending.filter { $0.failure == nil && $0.id != recorder.currentID } + uploaded).sorted { $0.startedAt > $1.startedAt }
        failedRecordings = pending.filter { $0.failure != nil }
    }

    func dismiss(_ recording: PendingRecording) {
        agent.recordings.discard(recording.id)
        reload()
    }

    func saveNotes(_ id: String, _ notes: String) {
        agent.meetings.setNotes(id: id, notes)
        reload()
    }

    func delete(_ meeting: CachedMeeting) {
        if let ref = meeting.ref { agent.meetingAudio.remove(ref: ref) }
        agent.meetings.delete(id: meeting.id)
        reload()
    }

    /// The audio file of a meeting if it is here. For a meeting another device recorded that has none, the notice names that device
    /// (`device`). A meeting this phone recorded before audio was kept has nothing to wait for.
    func audioState(_ meeting: CachedMeeting, device: String?) -> MeetingAudioState {
        guard let ref = meeting.ref else { return .none }
        if agent.meetingAudio.hasAudio(ref: ref) { return .ready(agent.meetingAudio.url(ref: ref)) }
        if agent.meetingAudio.wasRemoved(ref: ref) { return .removed }
        if meeting.recorder == agent.database.nodeID || meeting.recorder == nil { return .none }
        // Audio older than the limit is not fetched, so the notice must not promise it.
        if agent.database.keepRecordings.expired(startedAt: meeting.startedAt, now: Date()) { return .removed }
        return .waiting(device: device ?? "the recording device")
    }
}

/// The device that recorded a meeting, as the phone's chat history shows the device of a session. This phone for a meeting it recorded.
func meetingDevice(_ meeting: CachedMeeting, _ devices: PhoneSessionDevices?) -> RemoteDeviceLabel? {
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
            }
            Section("Meetings") {
                if model.meetings.isEmpty, model.waitingRecordings.isEmpty, model.failedRecordings.isEmpty {
                    Text("Nothing recorded yet.").foregroundStyle(.secondary)
                }
                ForEach(model.waitingRecordings) { recording in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                        Text(WaitingToTranscribe.text).font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("meeting-waiting-\(recording.id)")
                }
                ForEach(model.failedRecordings) { recording in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                        Text(recording.failure ?? "").font(.footnote).foregroundStyle(.red)
                        Button("Dismiss") { model.dismiss(recording) }.font(.footnote)
                    }
                    .accessibilityIdentifier("meeting-failed-\(recording.id)")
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
                            Text(meeting.summary.map { String($0.prefix(90)) } ?? meeting.summaryError ?? (meeting.isWaiting ? WaitingToTranscribe.text : "")).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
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
        .onAppear { model.reload(); devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current) }
        .onChange(of: sync.revision) { model.reload(); devices = sync.sessionDevices(thisDevice: PhoneDeviceName().current) }
        .accessibilityIdentifier("standalone-meetings")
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
    @State private var notes = ""
    /// The text typed and not saved yet. It is saved once typing pauses, and when the page or the app goes away.
    @State private var unsaved: String?
    @Environment(\.scenePhase) private var scenePhase

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var meeting: CachedMeeting? { model.meetings.first { $0.id == meetingID } }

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
                    Text(meeting.summary ?? meeting.summaryError ?? (meeting.isWaiting ? WaitingToTranscribe.text : "No summary.")).accessibilityIdentifier("meeting-summary")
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
    }

    private func flushNotes() {
        guard let text = unsaved else { return }
        unsaved = nil
        model.saveNotes(meetingID, text)
    }
}
