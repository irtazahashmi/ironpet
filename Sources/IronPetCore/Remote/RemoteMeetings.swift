import Foundation
import IronPetKit

/// The meeting routes, as calls on `IronPetAPI.meetings`. Summary and transcript text leaves the Mac here (SECURITY.md, "Meeting
/// transcripts record other people"). There is no route that serves an audio chunk and none that starts a recording: the phone can
/// read, ask about, rebuild and delete a meeting, stop the recording that is running, and upload an audio file to import.
@MainActor
package struct RemoteMeetings {
    package init(api: IronPetAPI) {
        self.api = api
    }

    package let api: IronPetAPI

    private var meetings: MeetingsAPI { api.meetings }

    package func list() async -> [String: Any] {
        ["meetings": RemoteWire.array(await meetings.list().map {
            RemoteMeeting(id: $0.id, date: $0.date, preview: $0.preview, hasSummary: $0.hasSummary, hasTranscript: $0.hasTranscript,
                          hasAudio: $0.hasAudio, active: $0.active, ref: $0.ref, title: $0.title)
        })]
    }

    package func state() -> [String: Any] {
        let status = meetings.status
        var object = RemoteWire.object(RemoteMeetingState(phase: status.phase, appName: status.appName, startedAt: status.startedAt,
                                                          chunksDone: status.chunksDone, chunksWaiting: status.chunksWaiting,
                                                          chunksFailed: status.chunksFailed, regenerating: meetings.regenerationID,
                                                          regenerationErrors: meetings.regenerationErrors))
        // For the desktop app's recording pill. A phone's decoder ignores the extra keys.
        object["recording_supported"] = meetings.recordingSupported
        // A server that takes `track` on a chunk and `counts` on `complete`. An older server lacks the key, and a desktop app on another
        // computer does not record for it, because it would build a room meeting of two voices on one track.
        object["client_recording"] = true
        object["elapsed_seconds"] = status.startedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
        object["current_speaker"] = meetings.currentSpeaker ?? NSNull()
        object["tracks"] = status.phase == "recording" || status.phase == "finishing"
            ? meetings.trackLevels.map { ["name": $0.name, "level": Double($0.level)] } : []
        return object
    }

    /// Starts a recording. The route is for the desktop app on this computer only.
    package func start(app: String?) throws -> [String: Any] {
        do { try meetings.startRecording(app: app) } catch let error as APIError {
            switch error.code {
            case .conflict: throw RemoteFailure(status: 409, code: "conflict", message: error.message)
            case .invalid: throw RemoteFailure.invalid(error.message)
            default: throw RemoteFailure(status: 503, code: "unavailable", message: error.message)
            }
        }
        return ["started": true]
    }

    /// The Markdown of one meeting's summary or transcript. A meeting without that file is a 404.
    package func text(_ id: String, _ kind: MeetingText) async throws -> [String: Any] {
        guard let text = try await meetings.text(MeetingTextRequest(id: id, kind: kind)) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "this meeting has no \(kind.rawValue) yet")
        }
        return RemoteWire.object(RemoteMeetingText(id: id, text: text))
    }

    /// Starts the rebuild and answers at once, since a full rebuild transcribes every chunk again. `state()` shows it running and why it failed.
    package func regenerate(_ id: String, mode: String?) async throws -> [String: Any] {
        let regeneration: MeetingRegeneration
        switch mode ?? "summary" {
        case "summary": regeneration = .summaryOnly
        case "full": regeneration = .full
        default: throw RemoteFailure.invalid("mode must be summary or full")
        }
        _ = try await meetings.get(id)
        if let reason = meetings.regenerationBlocked(id, mode: regeneration) {
            throw RemoteFailure(status: 409, code: "conflict", message: reason)
        }
        let api = api
        Task { @MainActor in try? await api.meetings.regenerate(RegenerateMeetingRequest(id: id, mode: regeneration)) }
        return ["started": id]
    }

    package func ask(_ id: String) async throws -> [String: Any] {
        await meetings.loaded()
        try meetings.ask(id)
        return ["asked": id]
    }

    package func delete(_ id: String) async throws -> [String: Any] {
        try await meetings.delete(id)
        return ["deleted": id]
    }

    package func beginUpload(id: String, fileName: String, size: Int64) throws -> [String: Any] {
        RemoteWire.object(try meetings.beginUpload(id: id, fileName: fileName, size: size))
    }

    package func uploadStatus(_ id: String) throws -> [String: Any] { RemoteWire.object(try meetings.uploadStatus(id: id)) }

    package func uploadPart(_ id: String, offset: Int64, data: Data) throws -> [String: Any] {
        RemoteWire.object(try meetings.appendUpload(id: id, offset: offset, data: data))
    }

    package func completeUpload(_ id: String) throws -> [String: Any] {
        try meetings.completeUpload(id: id)
        return ["accepted": id]
    }

    package func storeChunk(id: String, index: Int, data: Data, track: MeetingTrack = .room) throws -> [String: Any] {
        try meetings.storeChunk(id: id, index: index, data: data, track: track)
        return ["id": id, "index": index]
    }

    package func completeRecording(id: String, count: Int, startedAt: Date) throws -> [String: Any] {
        try meetings.completeRecording(id: id, count: count, startedAt: startedAt)
        return ["accepted": id]
    }

    /// Completes a recording of two tracks, from a computer with the desktop app. `counts` has `me` and `them`.
    package func completeRecording(id: String, counts: [MeetingTrack: Int], startedAt: Date, app: String?, speakerTimeline: SpeakerTimeline? = nil) throws -> [String: Any] {
        try meetings.completeRecording(id: id, counts: counts, startedAt: startedAt, app: app, speakerTimeline: speakerTimeline)
        return ["accepted": id]
    }

    /// Ends the recording that is running. With none running it is a 409.
    package func stop() throws -> [String: Any] {
        try meetings.stopRecording()
        return ["stopped": true]
    }
}
