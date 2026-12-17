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
    /// meeting this Mac recorded while it was not the host (it kept the recording and made no text). A folder that has a transcript
    /// already, or is being recorded now, is not offered: its text is made, or being made, here.
    package nonisolated static func hasAudio(ref: String, root: URL, isActive: (URL) -> Bool = { _ in false }) -> Bool {
        guard let folder = folder(ref: ref, root: root), !isActive(folder),
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path) else { return false }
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
        let chunks = !ownChunks && FileManager.default.fileExists(atPath: audio.path) ? try writeChunks(from: audio, into: folder) : []
        defer { for chunk in chunks { try? FileManager.default.removeItem(at: chunk) } }
        guard let record = MeetingLibrary.record(folder) else { throw RegenerationError(message: "The meeting folder could not be read.") }
        // Room meetings are asked for a title and speaker names too, as the iPhone's recordings are rooms.
        // The iPhone's recordings are rooms. A meeting this Mac recorded has no transcript header to take the app from.
        guard await regenerator.regenerate(record, mode: .full, appName: chunks.isEmpty ? "Meeting" : AudioApps.roomMeetingName) else {
            throw RegenerationError(message: regenerator.errors[record.id] ?? "The meeting could not be processed.")
        }
        let transcript = (try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? ""
        let summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        return MeetingProcessing.Output(transcript: transcript, summary: summary)
    }

    /// Decodes the audio into `room-NNN.wav` files of one chunk length each.
    private func writeChunks(from audio: URL, into folder: URL) throws -> [URL] {
        let samples = try decode(audio)
        let size = MeetingRecordingFormat.chunkSeconds * WAV.sampleRate
        var urls: [URL] = []
        var index = 1
        var start = 0
        do {
            while start < samples.count {
                let piece = samples[start..<min(start + size, samples.count)].map { Int16(max(-1, min(1, $0)) * Float(Int16.max)) }
                let url = folder.appendingPathComponent(String(format: "room-%03d.wav", index))
                try WAV.encode(piece).write(to: url, options: .atomic)
                urls.append(url)
                index += 1
                start += size
            }
        } catch {
            for url in urls { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        return urls
    }
}
