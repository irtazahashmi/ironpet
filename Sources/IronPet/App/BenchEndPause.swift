import Foundation
import IronPetCore
import IronPetMacServer

/// Test mode only: measures the sentence-end rule. Each WAV is fed through the real `DesktopFollowUpListener` and the real Parakeet
/// transcriber, faster than real time, once per end pause value. The listener counts time in the audio it was fed, so no clock runs.
/// Per clip and pause the result holds the sentences handed on and the audio time of each hand-over. Decodes are cached by their
/// audio, because two pause values decode the same audio up to the end of the first sentence.
@MainActor
final class BenchEndPause {
    static let shared = BenchEndPause()

    private(set) var progress: [String: Any] = ["state": "idle"]
    private var task: Task<Void, Never>?

    /// A decode keyed by the audio, so the next pause value does not repeat it.
    private final class CachedTranscriber: DesktopLiveTranscribing, @unchecked Sendable {
        private let lock = NSLock()
        private var known: [Int: String] = [:]
        private let inner = LiveParakeet()

        func transcribe(_ samples: [Float]) async throws -> String {
            var hasher = Hasher()
            hasher.combine(samples.count)
            samples.withUnsafeBytes { hasher.combine(bytes: $0) }
            let key = hasher.finalize()
            if let text = lock.withLock({ known[key] }) { return text }
            let text = try await inner.transcribe(samples)
            lock.withLock { known[key] = text }
            return text
        }
    }

    /// `clips` are `{id, path}`, `pauses` the end pause values in seconds, `out` a file that gets one JSON line per clip.
    func start(clips: [[String: Any]], pauses: [Double], out: String) -> [String: Any] {
        guard task == nil || (progress["state"] as? String) != "running" else { return ["ok": false, "error": "a measurement is running"] }
        guard !clips.isEmpty, !pauses.isEmpty, !out.isEmpty else { return ["ok": false, "error": "clips, pauses and out are required"] }
        FileManager.default.createFile(atPath: out, contents: nil)
        progress = ["state": "running", "done": 0, "total": clips.count]
        task = Task { [weak self] in
            if let engine = OnDeviceSpeech.shared.engine as? FluidSpeechEngine { _ = try? await engine.warmUpLive() }
            let transcriber = CachedTranscriber()
            guard let handle = FileHandle(forWritingAtPath: out) else { self?.progress = ["state": "failed", "error": "cannot write \(out)"]; return }
            var done = 0
            for clip in clips {
                guard let id = clip["id"] as? String, let path = clip["path"] as? String,
                      let data = FileManager.default.contents(atPath: path), let samples = try? BenchWav.samples(data) else { continue }
                let line = await Self.measure(id: id, samples: samples, pauses: pauses, transcriber: transcriber)
                if let bytes = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) {
                    handle.write(bytes)
                    handle.write(Data("\n".utf8))
                }
                done += 1
                self?.progress = ["state": "running", "done": done, "total": clips.count]
            }
            try? handle.close()
            self?.progress = ["state": "done", "done": done, "total": clips.count]
        }
        return ["ok": true, "started": true]
    }

    /// Seconds from the start to the end of the last 20 ms frame that is speech: louder than 0.015 and than a fifth of the peak.
    static func lastVoiced(_ samples: [Float]) -> Double {
        let frame = 320
        var levels: [Float] = []
        var at = 0
        while at + frame <= samples.count {
            var sum: Float = 0
            for value in samples[at..<at + frame] { sum += value * value }
            levels.append((sum / Float(frame)).squareRoot())
            at += frame
        }
        let peak = levels.max() ?? 0
        guard let last = levels.lastIndex(where: { $0 > max(0.015, peak * 0.2) }) else { return 0 }
        return Double(last + 1) * 0.02
    }

    private static func measure(id: String, samples: [Float], pauses: [Double], transcriber: any DesktopLiveTranscribing) async -> [String: Any] {
        // Three seconds of silence follow the clip, so the longest pause (and the trailing wait) can pass.
        let padded = samples + [Float](repeating: 0, count: 48_000)
        let chunk = 800
        var runs: [[String: Any]] = []
        for pause in pauses {
            let listener = DesktopFollowUpListener(transcriber: transcriber)
            listener.endPause = { pause }
            var fed = 0
            var sentences: [[String: Any]] = []
            listener.onSentence = { text, _ in sentences.append(["text": text, "at": Double(fed) / 16_000]) }
            var at = 0
            while at < padded.count {
                let part = Array(padded[at..<min(at + chunk, padded.count)])
                at += part.count
                fed = at
                listener.feed(part)
                await listener.step()
            }
            runs.append(["pause": pause, "sentences": sentences])
        }
        return ["id": id, "lastVoiced": lastVoiced(samples), "seconds": Double(samples.count) / 16_000, "runs": runs]
    }
}
