import AVFoundation
import Foundation
import IronPetCore
import SoundAnalysis

/// Apple's sound classifier (`SNClassifySoundRequest`, version 1) behind `DesktopSoundClassifying`. It reads one window of samples in
/// memory and returns the confidence of `finger_snapping` and `clapping`. Nothing is written to disk or sent anywhere, and the audio is
/// not logged. Calls run one at a time on a background queue. `@unchecked Sendable` holds because `request` is immutable after init and
/// every other use of the analyzer happens on `queue`.
final class LiveSoundClassifier: DesktopSoundClassifying, @unchecked Sendable {
    /// 0.5 s windows, the length the issue measured. The classifier may support only longer ones, then its own length is used and the
    /// window is padded with silence to it.
    static let windowSeconds = 0.5

    private let queue = DispatchQueue(label: "ironpet.sound-classifier", qos: .userInitiated)
    private let request: SNClassifySoundRequest?
    /// The window the request uses, in seconds.
    let window: Double

    /// Nil when the classifier cannot be built on this system.
    init?() {
        guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        let wanted = CMTime(seconds: Self.windowSeconds, preferredTimescale: 48_000)
        // The setter raises an exception for a length the model does not support.
        if Self.supports(request.windowDurationConstraint, wanted) { request.windowDuration = wanted }
        self.request = request
        window = request.windowDuration.seconds
    }

    private static func supports(_ constraint: SNTimeDurationConstraint, _ time: CMTime) -> Bool {
        switch constraint {
        case .enumeratedDurations(let durations): return durations.contains { CMTimeCompare($0, time) == 0 }
        case .durationRange(let range): return CMTimeRangeContainsTime(range, time: time)
        @unknown default: return false
        }
    }

    func classify(_ samples: [Float], sampleRate: Double) async -> [String: Double] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.analyse(samples, sampleRate: sampleRate)) }
        }
    }

    private func analyse(_ samples: [Float], sampleRate: Double) -> [String: Double] {
        guard let request, !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else { return [:] }
        let needed = Int((window * sampleRate).rounded(.up))
        let count = max(samples.count, needed)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return [:] }
        buffer.frameLength = AVAudioFrameCount(count)
        for index in 0..<count { channel[index] = index < samples.count ? samples[index] : 0 }
        let collector = Collector()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        do { try analyzer.add(request, withObserver: collector) } catch { return [:] }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        analyzer.removeAllRequests()
        return collector.best
    }

    /// The highest confidence each class had in any window of the audio.
    private final class Collector: NSObject, SNResultsObserving {
        private let lock = NSLock()
        private var scores: [String: Double] = [:]

        var best: [String: Double] {
            lock.lock()
            defer { lock.unlock() }
            return scores
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            lock.lock()
            defer { lock.unlock() }
            for name in DesktopSoundTriggers.classes {
                if let confidence = result.classification(forIdentifier: name)?.confidence { scores[name] = max(scores[name] ?? 0, confidence) }
            }
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {}
        func requestDidComplete(_ request: SNRequest) {}
    }
}
