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
    /// Writes one compressed file with one channel for each track. Each inner list is one track's chunks in order, joined end to end;
    /// a shorter track is padded with silence. One track gives a mono file. The default throws, so an encoder that cannot do it
    /// never lets the clean-up delete a recording.
    func encode(tracks: [[URL]], to destination: URL) throws
    /// What is in a compressed file, read to its end. Nil when it cannot be opened or read through. The default is nil, so the clean-up
    /// never deletes with an encoder that cannot check its file.
    func inspect(_ file: URL) -> MeetingAudioInfo?
}

extension MeetingAudioEncoding {
    public func encode(tracks: [[URL]], to destination: URL) throws { throw CocoaError(.featureUnsupported) }
    public func inspect(_ file: URL) -> MeetingAudioInfo? { nil }
}

/// The channels and length of a compressed meeting file, as `inspect` found them by reading it to the end.
public struct MeetingAudioInfo: Equatable, Sendable {
    public var channels: Int
    public var seconds: TimeInterval

    public init(channels: Int, seconds: TimeInterval) {
        self.channels = channels
        self.seconds = seconds
    }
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

/// AAC in an `.m4a` file at 16 kHz. A room or imported recording is mono at 32 kbit/s, about 14 MB for an hour. A call is stereo at
/// 48 kbit/s, about 21 MB for an hour: the microphone is the left channel and the other side the right, so a transcript can tell them
/// apart again. The WAV of one track is 115 MB an hour. Speech is the only content, and the transcribers read 16 kHz.
public struct AACMeetingAudio: MeetingAudioEncoding {
    public static let sampleRate = Double(WAV.sampleRate)
    public static let bitRate = 32_000
    public static let stereoBitRate = 48_000
    public static let fileName = "audio.m4a"
    /// Frames read or written at a time, so no file is held whole in memory.
    private static let block: AVAudioFrameCount = 16_384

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

    /// One channel for each track, in the order given. The chunks of a track are read one at a time, so the memory used is one chunk
    /// for each track and not the recording. The old file at `destination` stays until the new one is whole.
    public func encode(tracks: [[URL]], to destination: URL) throws {
        guard (1...2).contains(tracks.count), tracks.contains(where: { !$0.isEmpty }) else { throw CocoaError(.fileReadCorruptFile) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: tracks.count,
            AVEncoderBitRateKey: tracks.count == 1 ? Self.bitRate : Self.stereoBitRate,
        ]
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let file = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let readers = tracks.map { TrackReader(files: $0) }
            let capacity = Int(Self.block)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: Self.block) else { throw CocoaError(.fileWriteUnknown) }
            while true {
                let blocks = try readers.map { try $0.next(capacity) }
                let frames = blocks.map(\.count).max() ?? 0
                if frames == 0 { break }
                for (channel, samples) in blocks.enumerated() {
                    guard let data = buffer.floatChannelData?[channel] else { throw CocoaError(.fileWriteUnknown) }
                    for index in 0..<frames { data[index] = index < samples.count ? Float(samples[index]) / 32768 : 0 }
                }
                buffer.frameLength = AVAudioFrameCount(frames)
                try file.write(from: buffer)
            }
        }
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Reads the file to its end in blocks. Nil when it does not open, a read fails or it has fewer frames than its header says.
    public func inspect(_ file: URL) -> MeetingAudioInfo? {
        guard let source = try? AVAudioFile(forReading: file), source.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: Self.block) else { return nil }
        var frames: Int64 = 0
        while source.framePosition < source.length {
            let wanted = AVAudioFrameCount(min(Int64(Self.block), source.length - source.framePosition))
            do { try source.read(into: buffer, frameCount: wanted) } catch { return nil }
            if buffer.frameLength == 0 { break }
            frames += Int64(buffer.frameLength)
        }
        guard frames == source.length else { return nil }
        return MeetingAudioInfo(channels: Int(source.fileFormat.channelCount), seconds: Double(frames) / source.processingFormat.sampleRate)
    }

    /// For playback: a stereo file as a mono WAV in the temporary folder, each channel at half level, so every voice of a call is heard in
    /// both ears. The meeting file keeps its two channels. Nil for a file that is not stereo, which plays as it is. The caller deletes the
    /// copy when playback ends. Streams in blocks, so call it off the main thread.
    public static func centeredCopy(of file: URL) throws -> URL? {
        let source = try AVAudioFile(forReading: file)
        let channels = Int(source.processingFormat.channelCount)
        guard channels == 2 else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-playback-\(UUID().uuidString).wav")
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: source.processingFormat.sampleRate, AVNumberOfChannelsKey: 1,
                                           AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
            let out = try AVAudioFile(forWriting: copy, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let input = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: block),
                  let mixed = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: block) else { throw CocoaError(.fileWriteUnknown) }
            while source.framePosition < source.length {
                try source.read(into: input, frameCount: AVAudioFrameCount(min(Int64(block), source.length - source.framePosition)))
                guard input.frameLength > 0, let data = input.floatChannelData, let target = mixed.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
                for index in 0..<Int(input.frameLength) { target[index] = (data[0][index] + data[1][index]) * 0.5 }
                mixed.frameLength = input.frameLength
                try out.write(from: mixed)
            }
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
        return copy
    }

    /// Deletes a copy `centeredCopy` made. The file work is here and not in the players, which run on the main thread. A background task
    /// does it, so playback stopping never waits for the disk.
    public static func discard(_ copy: URL?) {
        guard let copy else { return }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: copy) }
    }

    /// The samples of one track, `count` at a time, loading a chunk file only when the one before it is used up.
    private final class TrackReader {
        private var files: [URL]
        private var samples: [Int16] = []
        private var position = 0

        init(files: [URL]) { self.files = files }

        func next(_ count: Int) throws -> [Int16] {
            var out: [Int16] = []
            while out.count < count {
                if position >= samples.count {
                    guard !files.isEmpty else { break }
                    samples = WAV.samples(of: try Data(contentsOf: files.removeFirst()))
                    position = 0
                    continue
                }
                let take = min(count - out.count, samples.count - position)
                out += samples[position..<position + take]
                position += take
            }
            return out
        }
    }

    /// Writes the file as 16 kHz 16-bit WAV chunks of `seconds` each, one run of chunks for each channel, calling `write` with the
    /// channel, the chunk number from 1 and the samples as each chunk fills. Returns the channel count. The memory used is one chunk for
    /// each channel. A file in another sample rate throws.
    @discardableResult
    public static func decodeChunks(_ file: URL, seconds: Int, write: (_ channel: Int, _ index: Int, _ samples: [Int16]) throws -> Void) throws -> Int {
        let source = try AVAudioFile(forReading: file)
        guard source.processingFormat.sampleRate == sampleRate, seconds > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: block) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let channels = Int(source.processingFormat.channelCount)
        let size = seconds * WAV.sampleRate
        var pending = [[Int16]](repeating: [], count: channels)
        var numbers = [Int](repeating: 1, count: channels)
        while source.framePosition < source.length {
            let wanted = AVAudioFrameCount(min(Int64(block), source.length - source.framePosition))
            try source.read(into: buffer, frameCount: wanted)
            if buffer.frameLength == 0 { break }
            guard let data = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
            for channel in 0..<channels {
                pending[channel] += UnsafeBufferPointer(start: data[channel], count: Int(buffer.frameLength)).map { Int16(max(-1, min(1, $0)) * Float(Int16.max)) }
                while pending[channel].count >= size {
                    try write(channel, numbers[channel], Array(pending[channel].prefix(size)))
                    pending[channel].removeFirst(size)
                    numbers[channel] += 1
                }
            }
        }
        for channel in 0..<channels where !pending[channel].isEmpty { try write(channel, numbers[channel], pending[channel]) }
        return channels
    }

    /// Decodes a meeting file into WAV chunks in `folder`, the way the recorder wrote them: `mic-NNN.wav` and `them-NNN.wav` from a
    /// stereo file, `room-NNN.wav` from a mono one. A failure removes the chunks written so far.
    public static func writeChunks(from file: URL, into folder: URL) throws {
        var written: [URL] = []
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let channels = try AVAudioFile(forReading: file).processingFormat.channelCount
            let names = channels == 2 ? ["mic", "them"] : ["room"]
            guard Int(channels) == names.count else { throw CocoaError(.fileReadUnsupportedScheme) }
            try decodeChunks(file, seconds: MeetingRecordingFormat.chunkSeconds) { channel, index, samples in
                let url = folder.appendingPathComponent(String(format: "\(names[channel])-%03d.wav", index))
                try WAV.encode(samples).write(to: url, options: .atomic)
                written.append(url)
            }
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    /// The 16 kHz samples of a compressed meeting file, as the transcribers read them (`PCMSamples`). A file in another rate is
    /// converted, and a stereo file is mixed down to mono, so both sides of a call are in the samples.
    public static func decode(_ file: URL) throws -> [Float] {
        let source = try AVAudioFile(forReading: file)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source.processingFormat, to: target) else { throw CocoaError(.fileReadUnsupportedScheme) }
        converter.downmix = true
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
