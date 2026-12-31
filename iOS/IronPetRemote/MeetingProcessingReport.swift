import Foundation
import IronPetKit

/// Wraps the transport that works on a recording, so the recorder's Live Activity follows it. The server gives the phone no signal that it
/// transcribes, so a recording that reached it shows as sent.
struct MeetingProcessingReport: MeetingRecordingTransport {
    let transport: any MeetingRecordingTransport
    /// Called with the recording id, the stage, and whether it is the last one.
    let report: @Sendable (String, MeetingActivitySnapshot.Stage, Bool) -> Void

    func sendRecordingChunk(id: String, index: Int, data: Data) async throws {
        do { try await transport.sendRecordingChunk(id: id, index: index, data: data) } catch {
            report(id, .queued, false)
            throw error
        }
    }

    func completeRecording(id: String, count: Int, startedAt: Date) async throws {
        do { try await transport.completeRecording(id: id, count: count, startedAt: startedAt) } catch {
            // The queue keeps the recording and tries again.
            report(id, .queued, false)
            throw error
        }
        report(id, .sentToMac, true)
    }
}
