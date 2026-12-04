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

    /// Runs the waiting chunks through the speech models. Only one run goes at a time.
    func process() {
        guard !draining, agent.speech.transcriptionReady else { reload(); return }
        draining = true
        processing = true
        let processor = agent.meetingProcessor()
        Task {
            await agent.recordings.drain(using: processor)
            draining = false
            processing = false
            reload()
            // A chunk that arrived during the run waits for the next one.
            if agent.speech.transcriptionReady, !agent.recordings.pending.isEmpty, !recorder.isRecording { process() }
        }
    }

    func rename(_ meeting: LocalMeeting, speaker: Int, to name: String) {
        agent.meetingProcessor().rename(meeting: meeting.id, speaker: speaker, to: name)
        reload()
    }

    func delete(_ meeting: LocalMeeting) {
        agent.meetings.delete(id: meeting.id)
        reload()
    }

    var needsModel: Bool { !agent.speech.transcriptionReady && (waiting > 0 || recorder.isRecording) }
}

struct StandaloneMeetingsView: View {
    let agent: StandaloneAgentModel
    private var model: StandaloneMeetingsModel { agent.meetingsModel }

    var body: some View {
        List {
            Section {
                recordButton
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
                        StandaloneMeetingDetail(model: model, meetingID: meeting.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                            Text(meeting.summary.map { String($0.prefix(90)) } ?? meeting.summaryError ?? "").font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .onDelete { offsets in offsets.map { model.meetings[$0] }.forEach(model.delete) }
            }
        }
        .navigationTitle("Meetings")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .onAppear { model.reload(); model.process() }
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
    @State private var naming: LocalMeeting.Speaker?
    @State private var name = ""

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var meeting: LocalMeeting? { model.meetings.first { $0.id == meetingID } }

    var body: some View {
        List {
            if let meeting {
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
        .navigationTitle("Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Who is this?", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $name)
            Button("Save") {
                if let meeting, let naming { model.rename(meeting, speaker: naming.id, to: name) }
                naming = nil
            }
            Button("Cancel", role: .cancel) { naming = nil }
        } message: { Text("The phone remembers this voice and labels it in later meetings.") }
    }
}
