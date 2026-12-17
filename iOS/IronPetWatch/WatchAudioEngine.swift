import AVFoundation
import Foundation
import IronPetKit
import Observation

enum WatchAudioError: LocalizedError {
    case permissionDenied
    case invalidInputFormat

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone access is required on Apple Watch."
        case .invalidInputFormat:
            return "Microphone input is unavailable."
        }
    }
}

/// Converts watch microphone buffers to 16 kHz mono 16-bit little-endian PCM and slices them
/// into `VoiceWire.frameBytes` (100 ms) chunks.
private final class WatchPCMChunker {
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(VoiceWire.sampleRate),
        channels: 1,
        interleaved: true
    )!

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var pending = Data()

    func append(_ buffer: AVAudioPCMBuffer) -> [Data] {
        guard let pcm = convert(buffer), !pcm.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        pending.append(pcm)
        var frames: [Data] = []
        while pending.count >= VoiceWire.frameBytes {
            frames.append(Data(pending.prefix(VoiceWire.frameBytes)))
            pending = Data(pending.dropFirst(VoiceWire.frameBytes))
        }
        return frames
    }

    func flush() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else { return nil }
        let usableCount = pending.count - (pending.count % MemoryLayout<Int16>.size)
        let remainder = usableCount > 0 ? Data(pending.prefix(usableCount)) : nil
        pending = Data()
        return remainder
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat)
        }
        guard let converter else { return nil }
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { return nil }

        var supplied = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, output.frameLength > 0, let samples = output.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }
}

/// Manages watchOS microphone capture (16 kHz mono PCM16 in 100 ms chunks) and sequential WAV playback.
@MainActor
@Observable
final class WatchAudioEngine: NSObject, WatchAudioPlayback, AVAudioPlayerDelegate {
    /// Playback volume controlled by the Digital Crown (`0.0...1.0`).
    var volume: Double = 0.8 {
        didSet {
            let clamped = min(max(volume, 0.0), 1.0)
            if clamped != volume {
                volume = clamped
                return
            }
            currentPlayer?.volume = Float(clamped)
        }
    }

    private(set) var isRecording: Bool = false
    private(set) var isPlaying: Bool = false

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private var chunker: WatchPCMChunker?
    @ObservationIgnored private var onPCMFrame: (@Sendable (Data) -> Void)?

    @ObservationIgnored private var playbackQueue: [Data] = []
    @ObservationIgnored private var currentPlayer: AVAudioPlayer?

    /// Requests microphone access, activates the watch audio session, and streams 100 ms PCM16 frames.
    func startRecording(onPCMFrame: @escaping @Sendable (Data) -> Void) async throws {
        stop()
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { throw WatchAudioError.permissionDenied }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [])
        try session.setActive(true)

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WatchAudioError.invalidInputFormat
        }

        let chunker = WatchPCMChunker()
        self.chunker = chunker
        self.onPCMFrame = onPCMFrame

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            for frame in chunker.append(buffer) {
                onPCMFrame(frame)
            }
        }

        do {
            try audioEngine.start()
            isRecording = true
        } catch {
            input.removeTap(onBus: 0)
            self.chunker = nil
            self.onPCMFrame = nil
            throw error
        }
    }

    /// Stops microphone capture and flushes any final partial PCM frame.
    func stopRecording() {
        guard isRecording else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        isRecording = false

        if let remainder = chunker?.flush(), let callback = onPCMFrame {
            callback(remainder)
        }
        chunker = nil
        onPCMFrame = nil
    }

    // MARK: - WatchAudioPlayback

    func enqueue(wav: Data) {
        guard !wav.isEmpty else { return }
        playbackQueue.append(wav)
        if currentPlayer == nil {
            playNext()
        }
    }

    func stop() {
        currentPlayer?.delegate = nil
        currentPlayer?.stop()
        currentPlayer = nil
        playbackQueue.removeAll()
        isPlaying = false
    }

    private func playNext() {
        guard !playbackQueue.isEmpty else {
            currentPlayer = nil
            isPlaying = false
            return
        }

        let wav = playbackQueue.removeFirst()
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playAndRecord && session.category != .playback {
                try? session.setCategory(.playAndRecord, mode: .default, options: [])
            }
            try? session.setActive(true)

            let player = try AVAudioPlayer(data: wav)
            player.delegate = self
            player.volume = Float(volume)
            player.prepareToPlay()
            currentPlayer = player
            isPlaying = player.play()
            if !isPlaying {
                currentPlayer = nil
                playNext()
            }
        } catch {
            currentPlayer = nil
            playNext()
        }
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.currentPlayer === player else { return }
            self.currentPlayer = nil
            self.playNext()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard self.currentPlayer === player else { return }
            self.currentPlayer = nil
            self.playNext()
        }
    }
}
