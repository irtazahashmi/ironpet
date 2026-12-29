import Foundation
import IronPetKit

/// Keeps one compressed recording for each finished meeting: once the transcript is done, `audio.m4a` holds the whole recording and
/// the `mic-`, `them-` and `room-` WAV chunks are deleted. A call is stereo, the microphone on the left and the other side on the
/// right, so Transcribe again can tell the sides apart from the file.
///
/// The chunks are deleted only after the file is checked in the same pass: it opens, reads to its end, has one channel for each track
/// and is not shorter than the longest track. Any doubt keeps them. The encoder writes a new file beside the old one and moves it in
/// when whole, so a stop in the middle leaves the old `audio.m4a` and every chunk, and the next run goes on.
package enum MeetingAudioCompaction {
    /// A length shorter than the recording by more than this many seconds fails the check.
    static let tolerance: TimeInterval = 0.1
    /// A leftover temporary file (`.audio.m4a.<uuid>`) is removed once it is older than this, so an encode that runs now is not cut.
    static let staleAfter: TimeInterval = 600

    /// The folders that lost their WAV chunks. Reads and writes files, so call it off the main thread, one run at a time. `isBusy` says
    /// whether a folder is being recorded, rebuilt, imported or processed; it is asked at the start of a folder and again just before
    /// its chunks are deleted.
    @discardableResult
    package static func run(root: URL, encoder: any MeetingAudioEncoding, isBusy: (URL) -> Bool, now: Date = Date()) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var compacted: [URL] = []
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true, !isBusy(folder) else { continue }
            removeStaleTemporaries(in: folder, now: now)
            if compact(folder, encoder: encoder, isBusy: isBusy) { compacted.append(folder) }
        }
        return compacted
    }

    /// True when the folder's chunks were deleted.
    private static func compact(_ folder: URL, encoder: any MeetingAudioEncoding, isBusy: (URL) -> Bool) -> Bool {
        guard let tracks = tracks(in: folder), isFinished(folder) else { return false }
        let audio = folder.appendingPathComponent(MacMeetingAudio.fileName)
        let longest = tracks.longest
        guard longest > 0 else { return false }
        func passes() -> Bool {
            guard let info = encoder.inspect(audio) else { return false }
            return info.channels == tracks.files.count && info.seconds >= longest - tolerance
        }
        if !passes() {
            do { try encoder.encode(tracks: tracks.files, to: audio) } catch { return false }
        }
        // The check and the deletion are one pass: nothing between them can make the file or the transcript worse, and a folder that
        // became busy is left for the next run.
        guard passes(), isFinished(folder), !isBusy(folder) else { return false }
        for url in tracks.files.flatMap({ $0 }) { try? FileManager.default.removeItem(at: url) }
        return true
    }

    /// The chunk files of each channel, in order. Nil when the folder has no chunks or a mix of tracks that is not a call, a room or a
    /// microphone alone.
    private static func tracks(in folder: URL) -> (files: [[URL]], longest: TimeInterval)? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var byTrack: [MeetingTrack: [(Int, URL)]] = [:]
        for name in names {
            guard let (track, index) = MeetingFolderScan.chunkName(name) else { continue }
            byTrack[track, default: []].append((index, folder.appendingPathComponent(name)))
        }
        let order: [MeetingTrack]
        switch Set(byTrack.keys) {
        case [.room]: order = [.room]
        case [.me, .them]: order = [.me, .them]
        case [.me]: order = [.me]
        case [.them]: order = [.them]
        default: return nil
        }
        let files = order.map { track in (byTrack[track] ?? []).sorted { $0.0 < $1.0 }.map(\.1) }
        let seconds = files.map { $0.reduce(0.0) { $0 + length(of: $1) } }
        return (files, seconds.max() ?? 0)
    }

    /// Seconds in a 16 kHz 16-bit WAV, from its size, so no chunk is read.
    private static func length(of url: URL) -> TimeInterval {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        return Double(max(0, size - 44)) / Double(WAV.sampleRate * 2)
    }

    /// The transcript has at least one speech line and no `(not transcribed: ...)` line. A summary that failed does not matter: it can
    /// be rebuilt from the transcript.
    package static func isFinished(_ folder: URL) -> Bool {
        guard let text = MeetingStore.readTranscript(folder) else { return false }
        let lines = text.components(separatedBy: "\n")
        return !lines.contains { $0.contains("(not transcribed:") } && lines.contains { $0.hasPrefix("[") }
    }

    private static func removeStaleTemporaries(in folder: URL, now: Date) {
        let prefix = ".\(MacMeetingAudio.fileName)."
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            let url = folder.appendingPathComponent(name)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > staleAfter { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Transcribe again

    /// The chunks Transcribe again reads. A folder with its own WAV chunks is read as it is. One that was compressed is decoded from
    /// `audio.m4a` into a temporary folder outside the meeting, which the caller removes with `discard`, so the meeting folder never
    /// holds chunks that the clean-up could take for the recording. Reads files, so call it off the main thread.
    package static func chunks(of meeting: MeetingRecord,
                               decode: (@Sendable (_ file: URL, _ folder: URL) throws -> Void)?) throws -> (MeetingFolderScan.Result, scratch: URL?) {
        let folder = meeting.folder
        let audio = folder.appendingPathComponent(MacMeetingAudio.fileName)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard !names.contains(where: { MeetingFolderScan.chunkName($0) != nil }), FileManager.default.fileExists(atPath: audio.path) else {
            return (try MeetingFolderScan.scan(folder), nil)
        }
        guard let decode else { throw RegenerationError(message: "This device cannot read the saved recording.") }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-regenerate-\(UUID().uuidString)", isDirectory: true)
        let decoded: MeetingFolderScan.Result
        do {
            try decode(audio, scratch)
            decoded = try MeetingFolderScan.scan(scratch)
        } catch {
            discard(scratch)
            throw RegenerationError(message: "Could not read the saved recording: \(error.localizedDescription) The transcript and summary are unchanged.")
        }
        // The decoded chunks are new files, so the clock comes from the meeting: its date when the recorder wrote the exact start,
        // else the minute in the folder name.
        let minute = MeetingLibrary.date(folderName: folder.lastPathComponent)
        let exact = minute.flatMap { meeting.date >= $0 && meeting.date < $0.addingTimeInterval(60) ? meeting.date : nil }
        let result = MeetingFolderScan.Result(chunks: decoded.chunks, startedAt: exact ?? minute ?? meeting.date,
                                              appName: MeetingFolderScan.appName(fromTranscript: MeetingStore.readTranscript(folder)))
        return (result, scratch)
    }

    package static func discard(_ scratch: URL) { try? FileManager.default.removeItem(at: scratch) }
}
