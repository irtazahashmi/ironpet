import Foundation
import IronPetKit

/// The Mac's side of meeting processing on one device (sync step 7e). The job host transcribes and summarises the meetings that are
/// designated to it (`MeetingProcessing`) from the compressed audio that sync delivered (`audio.m4a`, step 7c), with the same
/// transcriber, speaker recognition and summary agent as Regenerate.
///
/// The audio is decoded into `room-NNN.wav` chunks of `MeetingRecordingFormat.chunkSeconds`, which the regenerator reads like a room
/// recording, and the chunks are removed afterwards, so the folder keeps its compressed file only.
@MainActor
package final class MeetingProcessingMac {
    package let root: URL
    private let regenerator: MeetingRegenerator
    private let log: SyncFiles?
    private let decode: @Sendable (URL) throws -> [Float]
    private let isActive: @Sendable (URL) -> Bool

    /// `decode` turns `audio.m4a` into 16 kHz samples (`AACMeetingAudio.decode` on a Mac).
    package init(root: URL, regenerator: MeetingRegenerator, log: SyncFiles? = SyncFiles.shared,
                 isActive: @escaping @Sendable (URL) -> Bool = { _ in false }, decode: @escaping @Sendable (URL) throws -> [Float]) {
        self.root = root
        self.regenerator = regenerator
        self.log = log
        self.decode = decode
        self.isActive = isActive
    }

    package nonisolated static let audioName = MacMeetingAudio.fileName

    /// The folder of a meeting, by its ref.
    package nonisolated static func folder(ref: String, root: URL) -> URL? {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.first { MeetingIdentity.storedRef(folder: $0) == ref }
    }

    /// Whether the audio of a meeting is here, so it can be processed: the compressed file that sync delivered, or the WAV chunks of a
    /// meeting this Mac recorded while it was not the host (it kept the recording and made no text). A folder with a saved transcript
    /// (in the `meetings` table, or `transcript.md` without a database), or one being recorded now, is not offered: its text is made, or
    /// being made, here, and whatever the log says, it is not made twice.
    package nonisolated static func hasAudio(ref: String, root: URL, isActive: (URL) -> Bool = { _ in false }) -> Bool {
        guard let folder = folder(ref: ref, root: root), !isActive(folder),
              MeetingStore.readTranscript(folder) == nil else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(audioName).path) || !MeetingAudioChunks.groups(in: folder).isEmpty
    }

    /// The host that runs the meetings designated to this Mac. Nil when the database has no change log.
    package func host(database: Database, node: @escaping @Sendable () -> String?, jobHost: @escaping @Sendable () -> String?) -> MeetingProcessingHost {
        let root = root
        return MeetingProcessingHost(
            database: database, node: node, jobHost: jobHost,
            hasAudio: { [isActive] in Self.hasAudio(ref: $0, root: root, isActive: isActive) },
            // The host keeps this adapter alive: nothing else holds it, and the adapter never refers to the host, so there is no cycle.
            process: { ref in try await self.process(ref: ref) },
            persist: { [log] ref, _ in
                guard let folder = Self.folder(ref: ref, root: root), let log else { return }
                // A meeting this Mac recorded is logged from its files, as after Regenerate. One another device recorded already has its text
                // in the log, and the catch-up must not read the files as an edit made here.
                if let recorder = log.meetingRecorders()[ref], recorder != log.nodeID { log.keep(meeting: folder, id: ref) } else { log.meeting(folder) }
            })
    }

    /// Transcribes and summarises one meeting. Throws with the reason when it cannot, which releases the claim.
    package func process(ref: String) async throws -> MeetingProcessing.Output {
        guard let folder = Self.folder(ref: ref, root: root) else { throw RegenerationError(message: "The meeting is not on this Mac.") }
        // The summary is built around the notes, which may still wait to be written into the folder.
        if let log, let ref = MeetingIdentity.storedRef(folder: folder) {
            SyncedMeetings.writeNotes(id: ref, in: folder, log: log)
        }
        // The compressed file becomes chunks. A folder with its own WAV chunks (a meeting this Mac recorded) is read as it is, even when
        // it also holds an `audio.m4a` made for a device that asked: decoding that too would transcribe the meeting twice.
        let audio = folder.appendingPathComponent(Self.audioName)
        let ownChunks = !MeetingAudioChunks.groups(in: folder).isEmpty
        var chunks: [URL] = []
        if !ownChunks && FileManager.default.fileExists(atPath: audio.path) {
            let decode = decode
            chunks = try await Task.detached { try MeetingProcessingChunks.write(from: audio, into: folder, decode: decode) }.value
        }
        let output: MeetingProcessing.Output
        do {
            output = try await regenerate(folder: folder, chunked: !chunks.isEmpty)
        } catch {
            await MeetingProcessingChunks.remove(chunks)
            throw error
        }
        await MeetingProcessingChunks.remove(chunks)
        return output
    }

    private func regenerate(folder: URL, chunked: Bool) async throws -> MeetingProcessing.Output {
        guard let record = MeetingLibrary.record(folder) else { throw RegenerationError(message: "The meeting folder could not be read.") }
        // Room meetings are asked for a title and speaker names too, as the iPhone's recordings are rooms.
        // The iPhone's recordings are rooms. A meeting this Mac recorded has no transcript header to take the app from.
        guard await regenerator.regenerate(record, mode: .full, appName: !chunked ? "Meeting" : AudioApps.roomMeetingName) else {
            throw RegenerationError(message: regenerator.errors[record.id] ?? "The meeting could not be processed.")
        }
        // Read where the regenerator saved them: the `meetings` table, or the files when there is no database. A run that saved no text
        // fails, so the claim is released and no empty transcript reaches the log.
        guard let transcript = MeetingStore.readTranscript(folder), !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RegenerationError(message: "The meeting has no transcript after it was processed.")
        }
        let summary = MeetingStore.readSummary(folder)
        return MeetingProcessing.Output(transcript: transcript, summary: summary)
    }
}
