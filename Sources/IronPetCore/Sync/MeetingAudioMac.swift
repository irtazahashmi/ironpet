import Foundation
import IronPetKit

/// The audio of the meetings on this Mac (sync step 7c): the storage `MeetingAudioSync` reads and writes, and what the remote routes
/// answer. Each meeting folder holds at most one compressed file, `audio.m4a`, either made from the recording's WAV chunks the first time
/// a device asks for it, or received from the device that recorded the meeting. Once a meeting has a finished transcript, the clean-up
/// (`MeetingAudioCompaction`) keeps `audio.m4a` only and deletes the WAV chunks; Transcribe again then decodes the file.
///
/// The record sync writes a meeting another device recorded as a folder with no audio (`SyncedMeetings`); the folder is where the audio
/// lands, so a meeting whose audio has not come yet is a folder with no `audio.m4a`.
package final class MacMeetingAudio: MeetingAudioExpiring, @unchecked Sendable {
    package static let fileName = "audio.m4a"
    /// Left in a meeting folder when the Keep recordings limit deleted its audio, so the meeting can say so.
    package static let removedName = "audio.removed"
    private static let markerName = "audio.pushed"

    private let root: URL
    private let log: SyncFiles?
    private let lock = NSLock()
    private var encoderValue: (any MeetingAudioEncoding)?
    private var activeValue: URL?

    package init(root: URL, log: SyncFiles? = SyncFiles.shared, encoder: (any MeetingAudioEncoding)? = nil) {
        self.root = root
        self.log = log
        encoderValue = encoder
    }

    /// Makes the compressed file from a recording's chunks. Without one a recording that has no `audio.m4a` is not offered.
    package var encoder: (any MeetingAudioEncoding)? {
        get { lock.withLock { encoderValue } }
        set { lock.withLock { encoderValue = newValue } }
    }

    /// The folder being recorded now, whose chunks are not all written. Not offered, and not encoded, until the recording ends.
    package var activeFolder: URL? {
        get { lock.withLock { activeValue } }
        set { lock.withLock { activeValue = newValue } }
    }

    /// Compared by path: the folder the recorder names and the one the directory listing gives differ in a trailing slash.
    private func isActive(_ folder: URL) -> Bool { activeFolder?.standardizedFileURL.path == folder.standardizedFileURL.path }

    // MARK: Storage

    package func wanted() -> [MeetingAudioItem] {
        guard let log else { return [] }
        let recorders = log.meetingRecorders(), node = log.nodeID
        return meetings().compactMap { folder, ref, started in
            guard let recorder = recorders[ref], recorder != node, !exists(folder.appendingPathComponent(Self.fileName)) else { return nil }
            return MeetingAudioItem(ref: ref, startedAt: started)
        }
    }

    package func offered() -> [MeetingAudioItem] {
        let recorders = log?.meetingRecorders() ?? [:], node = log?.nodeID
        return meetings().compactMap { folder, ref, started in
            guard !isActive(folder), recorders[ref] == nil || recorders[ref] == node else { return nil }
            guard exists(folder.appendingPathComponent(Self.fileName)) || !MeetingAudioChunks.groups(in: folder).isEmpty else { return nil }
            return MeetingAudioItem(ref: ref, startedAt: started)
        }
    }

    package func destination(ref: String) -> URL {
        (folder(ref: ref) ?? root.appendingPathComponent("unknown-meeting", isDirectory: true)).appendingPathComponent(Self.fileName)
    }

    /// The compressed audio of a meeting, made from its WAV chunks when there is none yet. The encode runs off the caller's thread.
    package func file(ref: String) async throws -> URL? {
        guard let folder = folder(ref: ref), !isActive(folder) else { return nil }
        let file = folder.appendingPathComponent(Self.fileName)
        if exists(file) { return file }
        let groups = MeetingAudioChunks.groups(in: folder)
        guard !groups.isEmpty, let encoder else { return nil }
        return try await Task.detached(priority: .utility) {
            try encoder.encode(groups: groups, to: file)
            return file
        }.value
    }

    package func hasPushed(ref: String, peer: String) -> Bool { marker(ref).map { $0.has(peer) } ?? false }
    package func markPushed(ref: String, peer: String) { marker(ref)?.add(peer) }

    // MARK: Keep recordings

    /// Processed meetings (they have a transcript) that still hold audio, a compressed file or WAV chunks. A meeting with no transcript is
    /// not listed: its chunks are what the transcript is made from, and the recording being made now is not finished.
    package func expirable() -> [MeetingAudioItem] {
        meetings().compactMap { folder, ref, started in
            guard !isActive(folder), MeetingStore.hasTranscript(folder) else { return nil }
            guard exists(folder.appendingPathComponent(Self.fileName)) || !MeetingAudioChunks.groups(in: folder).isEmpty else { return nil }
            return MeetingAudioItem(ref: ref, startedAt: started)
        }
    }

    /// Deletes the compressed file, its part file, the WAV chunks and the record of what was sent, and leaves `audio.removed`.
    package func removeAudio(ref: String) {
        guard let folder = folder(ref: ref), !isActive(folder) else { return }
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where MeetingAudioChunks.chunkIndex(name) != nil {
            try? manager.removeItem(at: folder.appendingPathComponent(name))
        }
        let file = folder.appendingPathComponent(Self.fileName)
        MeetingAudioReceiver.removePart(of: file)
        for url in [file, folder.appendingPathComponent(Self.markerName)] { try? manager.removeItem(at: url) }
        try? Data().write(to: folder.appendingPathComponent(Self.removedName))
    }

    // MARK: Routes

    /// A slice of the meeting's audio, or nil when this Mac has none (and cannot make it).
    package func slice(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice? {
        guard let file = try await file(ref: ref), let total = MeetingAudioReceiver.size(file), offset >= 0, offset <= total else { return nil }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return MeetingAudioSlice(data: try handle.read(upToCount: min(max(length, 1), MeetingAudioSync.sliceBytes)) ?? Data(), total: total)
    }

    /// What this Mac holds of the audio. Nil when it does not know the meeting.
    package func progress(ref: String) -> MeetingAudioProgress? {
        guard folder(ref: ref) != nil else { return nil }
        return MeetingAudioReceiver.progress(destination(ref: ref))
    }

    /// Takes a slice a device sent. Nil when this Mac does not know the meeting yet: its records have not synced.
    package func receive(ref: String, offset: Int64, total: Int64, data: Data) throws -> MeetingAudioProgress? {
        guard folder(ref: ref) != nil else { return nil }
        // A device sends audio only for a meeting it recorded. This Mac makes the file of its own meetings from their chunks.
        if let log, log.meetingRecorders()[ref] == log.nodeID { return nil }
        return try MeetingAudioReceiver.receive(data, at: offset, total: total, into: destination(ref: ref))
    }

    // MARK: Folders

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func marker(_ ref: String) -> MeetingAudioMarkers? {
        folder(ref: ref).map { MeetingAudioMarkers(file: $0.appendingPathComponent(Self.markerName)) }
    }

    /// Every meeting folder with its id and start.
    private func meetings() -> [(URL, String, Date)] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let ref = MeetingIdentity.storedRef(folder: folder), let started = MeetingLibrary.date(folderName: folder.lastPathComponent) else { return nil }
            return (folder, ref, started)
        }
    }

    private func folder(ref: String) -> URL? {
        guard RecordID.parse(ref)?.kind == .meeting else { return nil }
        return meetings().first { $0.1 == ref }?.0
    }
}
