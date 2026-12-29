import Foundation
import IronPetKit

/// The disk and decode work of `MeetingProcessingMac`, kept out of its main-actor file. `MeetingProcessingMac.process` awaits these
/// through `Task.detached`, so decoding up to four hours of audio and writing the chunks never runs on the main thread.
enum MeetingProcessingChunks {
    /// Decodes the audio into `room-NNN.wav` files of one chunk length each.
    static func write(from audio: URL, into folder: URL, decode: @Sendable (URL) throws -> [Float]) throws -> [URL] {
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

    /// Removes the chunks off the calling thread.
    static func remove(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        await Task.detached { for url in urls { try? FileManager.default.removeItem(at: url) } }.value
    }
}
