import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Turns the WAV chunks of a recording into the one compressed file that devices exchange. The Mac and the phone use `AACMeetingAudio`;
/// the protocol keeps the Foundation-only code free of AVFoundation.
public protocol MeetingAudioEncoding: Sendable {
    /// Writes one compressed file from `groups`, in order. The files of one group are chunks of the same stretch of the meeting (the
    /// microphone and the other side of a call) and are mixed into one mono signal.
    func encode(groups: [[URL]], to destination: URL) throws
}

/// The WAV chunks of a recording, grouped by chunk number: `mic-003.wav` and `them-003.wav` are one group, `room-003.wav` is another.
public enum MeetingAudioChunks {
    /// Chunk groups in order, each with the files of every track that has that number. Nil index gaps are skipped.
    public static func groups(in folder: URL) -> [[URL]] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var byIndex: [Int: [URL]] = [:]
        for name in names.sorted() {
            guard let parsed = chunkIndex(name) else { continue }
            byIndex[parsed, default: []].append(folder.appendingPathComponent(name))
        }
        return byIndex.keys.sorted().map { byIndex[$0] ?? [] }
    }

    /// `mic-001.wav`, `them-012.wav` or `room-003.wav` gives 1, 12 or 3.
    package static func chunkIndex(_ name: String) -> Int? {
        let parts = name.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, ["mic", "them", "room"].contains(String(parts[0])), parts[1].hasSuffix(".wav") else { return nil }
        return Int(parts[1].dropLast(4))
    }

    /// The samples of the chunk files added together, clamped to 16 bits. The result is as long as the longest file.
    public static func mix(_ files: [URL]) -> [Int16] {
        let tracks = files.compactMap { (try? Data(contentsOf: $0)).map(WAV.samples(of:)) }
        guard var mixed = tracks.first.map({ $0.map(Int32.init) }) else { return [] }
        for track in tracks.dropFirst() {
            if track.count > mixed.count { mixed += [Int32](repeating: 0, count: track.count - mixed.count) }
            for (index, sample) in track.enumerated() { mixed[index] += Int32(sample) }
        }
        return mixed.map { Int16(clamping: $0) }
    }
}

#if canImport(AVFoundation)

/// AAC in an `.m4a` file: 16 kHz mono at 32 kbit/s, about 14 MB for an hour against 115 MB of WAV for each track. Speech is the only
/// content, and the transcribers read 16 kHz, so nothing the transcript needs is lost.
public struct AACMeetingAudio: MeetingAudioEncoding {
    public static let sampleRate = Double(WAV.sampleRate)
    public static let bitRate = 32_000
    public static let fileName = "audio.m4a"

    public init() {}

    public func encode(groups: [[URL]], to destination: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.bitRate,
        ]
        // Written beside the destination and moved in when whole, so a file that is there is always a finished one.
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var wrote = false
        do {
            // The file is closed when `file` goes out of scope, which writes the trailer.
            let file = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            for files in groups {
                let samples = MeetingAudioChunks.mix(files)
                guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                      let channel = buffer.floatChannelData?[0] else { continue }
                for (index, sample) in samples.enumerated() { channel[index] = Float(sample) / 32768 }
                buffer.frameLength = AVAudioFrameCount(samples.count)
                try file.write(from: buffer)
                wrote = true
            }
        }
        guard wrote else { throw CocoaError(.fileReadCorruptFile) }
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// The 16 kHz samples of a compressed meeting file, as the transcribers read them (`PCMSamples`). A file in another rate or channel
    /// layout is converted.
    public static func decode(_ file: URL) throws -> [Float] {
        let source = try AVAudioFile(forReading: file)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source.processingFormat, to: target) else { throw CocoaError(.fileReadUnsupportedScheme) }
        var samples: [Float] = []
        let capacity: AVAudioFrameCount = 16_384
        // `read` throws at the end of the file, so the last read asks only for the frames that are left.
        while source.framePosition < source.length {
            let frames = AVAudioFrameCount(min(Int64(capacity), source.length - source.framePosition))
            guard let input = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: capacity),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(capacity) * sampleRate / source.processingFormat.sampleRate) + 1024) else { break }
            try source.read(into: input, frameCount: frames)
            if input.frameLength == 0 { break }
            var supplied = false
            var failure: NSError?
            converter.convert(to: output, error: &failure) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            if let failure { throw failure }
            if let channel = output.floatChannelData?[0] { samples += UnsafeBufferPointer(start: channel, count: Int(output.frameLength)) }
        }
        return samples
    }
}

#endif
