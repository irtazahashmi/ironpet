import Foundation

/// The cheap check that runs on every chunk of the open microphone: is there a short, loud peak? Only a peak that passes is handed on,
/// as the 0.5 s of audio around it, for the classifier. Pure and Foundation-only. It keeps at most 1.5 s of samples in memory and never
/// writes, sends or logs them.
///
/// A hit is a 10 ms frame whose peak is at least 0.1 of full scale and at least 18 dB above the median frame peak of the last second,
/// and the level falls back (under 30 % of the peak) 60 ms later. Speech and a held note do not fall back that fast.
package struct DesktopSoundGate {
    package static let sampleRate = 16_000
    /// 10 ms.
    package static let frame = 160
    package static let minimumPeak: Float = 0.1
    package static let riseDecibels: Float = 18
    /// Frames of history the median is taken over: one second.
    package static let historyFrames = 100
    /// A gate with less history than this has not heard the room yet and finds nothing: half a second after the start or a reset.
    package static let warmUpFrames = 50
    /// The level must have fallen under `fallRatio` of the peak this many frames later (60 ms).
    package static let fallFrames = 6
    package static let fallRatio: Float = 0.3
    /// A hit this soon after the last one is the same sound's tail.
    package static let refractoryFrames = 10
    /// The window the classifier gets: 0.1 s before the peak, 0.4 s from it.
    package static let before = 1_600
    package static let after = 6_400
    /// The most samples kept: 1.5 s.
    package static let capacity = 24_000

    /// What the classifier is given. `at` is when the peak was heard.
    package struct Hit: Equatable {
        package var window: [Float]
        package var at: Date
    }

    private struct Candidate {
        var frame: Int
        var sample: Int
        var peak: Float
        var confirmed = false
    }

    private var ring: [Float] = []
    /// Samples fed since the last reset. `ring` holds the last `ring.count` of them.
    private var total = 0
    /// Samples that are inside a frame already looked at.
    private var framed = 0
    private var frameNumber = 0
    private var peaks: [Float] = []
    private var lastHitFrame = -Int.max / 2
    private var candidates: [Candidate] = []

    package init() {}

    /// Samples held now. Never more than `capacity`.
    package var bufferedCount: Int { ring.count }

    /// A peak was seen and its window is not complete yet, so the sound is still being collected.
    package var hasPending: Bool { !candidates.isEmpty }

    package var isEmpty: Bool { total == 0 }

    package mutating func reset() {
        ring.removeAll(keepingCapacity: false)
        peaks.removeAll()
        candidates.removeAll()
        total = 0
        framed = 0
        frameNumber = 0
        lastHitFrame = -Int.max / 2
    }

    /// Takes the next chunk of 16 kHz mono samples, which ended at `now`. Returns the windows to classify, one per peak.
    package mutating func feed(_ samples: [Float], now: Date) -> [Hit] {
        ring.append(contentsOf: samples)
        total += samples.count
        if ring.count > Self.capacity { ring.removeFirst(ring.count - Self.capacity) }
        let start = total - ring.count
        while total - framed >= Self.frame {
            let from = framed - start
            // A chunk longer than the buffer pushed the oldest samples out before they were framed.
            if from < 0 { framed = start; continue }
            var peak: Float = 0
            var at = from
            for index in from..<(from + Self.frame) where abs(ring[index]) > peak {
                peak = abs(ring[index])
                at = index
            }
            look(peak: peak, sample: start + at)
            framed += Self.frame
            frameNumber += 1
        }
        return collect(start: start, now: now)
    }

    private mutating func look(peak: Float, sample: Int) {
        for index in candidates.indices where !candidates[index].confirmed && frameNumber - candidates[index].frame == Self.fallFrames {
            candidates[index].confirmed = peak < candidates[index].peak * Self.fallRatio
        }
        // A peak that did not fall back is not a short sound.
        candidates.removeAll { !$0.confirmed && frameNumber - $0.frame >= Self.fallFrames }
        if peak >= Self.minimumPeak, peaks.count >= Self.warmUpFrames, frameNumber - lastHitFrame >= Self.refractoryFrames,
           peak >= Self.median(peaks) * pow(10, Self.riseDecibels / 20) {
            candidates.append(Candidate(frame: frameNumber, sample: sample, peak: peak))
            lastHitFrame = frameNumber
        }
        peaks.append(peak)
        if peaks.count > Self.historyFrames { peaks.removeFirst() }
    }

    /// The median, with a floor so that a silent room does not make every click a hit of infinite rise.
    private static func median(_ values: [Float]) -> Float { max(values.sorted()[values.count / 2], 0.001) }

    private mutating func collect(start: Int, now: Date) -> [Hit] {
        var hits: [Hit] = []
        candidates.removeAll { candidate in
            guard candidate.confirmed, total >= candidate.sample + Self.after else { return false }
            let from = candidate.sample - Self.before
            var window = [Float](repeating: 0, count: Self.before + Self.after)
            for offset in 0..<window.count {
                let index = from + offset - start
                if index >= 0, index < ring.count { window[offset] = ring[index] }
            }
            let ago = Double(total - candidate.sample) / Double(Self.sampleRate)
            hits.append(Hit(window: window, at: now.addingTimeInterval(-ago)))
            return true
        }
        return hits
    }
}
