import Foundation

/// The one cleanup every transcription path runs on a speech model's answer: it drops text the model made up on silence or room
/// noise, then removes filler words. It works on the audio that was transcribed, so it does not depend on which engine or server
/// answered, and it holds no phrase list, so it does not depend on the language either.
public enum SpeechCleanup {
    /// A clip or a stretch below this RMS (Int16 scale, about -50 dBFS) is silent.
    public static let silentRMS: Double = 80
    /// A frame at or above this RMS (about -30 dBFS) is voiced whatever the noise floor is.
    public static let loudRMS: Double = 1000
    /// A frame is also voiced when it is this many times the clip's noise floor.
    public static let floorRatio: Double = 3
    /// The frame length of the voice-activity check.
    public static let frameSeconds = 0.03
    /// The noise floor is this share of the frames, counted from the quietest.
    public static let floorPercentile = 0.1
    /// A segment needs this much voiced time, or this share of its own length when that is less.
    public static let minVoicedSeconds = 0.2
    public static let minVoicedShare = 0.25
    /// Whisper's own rule: no speech likely and low confidence.
    public static let noSpeechProb = 0.6
    public static let avgLogprob = -1.0

    /// Drops the segments the audio does not support, then removes filler words when `removeFillers` is set.
    /// `samples` are the 16 kHz samples that were transcribed. With none, only Whisper's own rule applies.
    public static func clean(_ segments: [TimedSegment], samples: [Int16], removeFillers: Bool) -> [TimedSegment] {
        let activity = samples.isEmpty ? nil : Activity(samples: samples)
        let kept = segments.filter { keep($0, samples: samples, activity: activity) }
        return TranscriptCleanup.cleanAutomatically(kept, enabled: removeFillers)
    }

    /// The same cleanup for a transcript that has no timing, such as a server's plain `json` answer. The text is checked against
    /// the level of the whole clip. Returns an empty string when the clip is silent.
    public static func clean(text: String, reported: DictationLanguage? = nil, samples: [Int16], removeFillers: Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let segment = TimedSegment(start: 0, end: 0, text: trimmed, reportedLanguage: reported)
        return clean([segment], samples: samples, removeFillers: removeFillers).map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the audio and the model's own scores support this segment.
    public static func keep(_ segment: TimedSegment, samples: [Int16]) -> Bool {
        keep(segment, samples: samples, activity: samples.isEmpty ? nil : Activity(samples: samples))
    }

    private static func keep(_ segment: TimedSegment, samples: [Int16], activity: Activity?) -> Bool {
        if let noSpeech = segment.noSpeechProb, let logprob = segment.avgLogprob,
           noSpeech > noSpeechProb, logprob < avgLogprob { return false }
        guard let activity else { return true }
        // A text-only answer is one segment with no time range, so it is judged by the whole clip.
        guard segment.end > segment.start else { return activity.clipRMS >= silentRMS }
        return activity.hasVoice(from: segment.start, to: segment.end)
    }

    public static func rms(_ samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Int64(0)) { $0 + Int64($1) * Int64($1) }
        return (Double(sum) / Double(samples.count)).squareRoot()
    }

    /// The level of each 30 ms frame of one clip, and the clip's noise floor.
    private struct Activity {
        let frameLength: Int
        let frames: [Double]
        let floor: Double
        let clipRMS: Double
        let sampleCount: Int

        init(samples: [Int16]) {
            let length = max(1, Int(SpeechCleanup.frameSeconds * Double(WAV.sampleRate)))
            let levels = stride(from: 0, to: samples.count, by: length).map {
                SpeechCleanup.rms(samples[$0..<min($0 + length, samples.count)])
            }
            let sorted = levels.sorted()
            frameLength = length
            frames = levels
            sampleCount = samples.count
            clipRMS = SpeechCleanup.rms(samples[...])
            floor = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * SpeechCleanup.floorPercentile))]
        }

        func hasVoice(from start: TimeInterval, to end: TimeInterval) -> Bool {
            let rate = Double(WAV.sampleRate)
            let from = min(max(Int(start * rate), 0), sampleCount)
            let to = min(max(Int(end * rate), from), sampleCount)
            // A range outside the clip says nothing about the audio.
            guard to > from else { return true }
            let voiced = frames[(from / frameLength)...((to - 1) / frameLength)].filter {
                $0 >= SpeechCleanup.silentRMS && ($0 >= SpeechCleanup.loudRMS || $0 >= SpeechCleanup.floorRatio * floor)
            }.count
            let needed = min(SpeechCleanup.minVoicedSeconds, SpeechCleanup.minVoicedShare * Double(to - from) / rate)
            return Double(voiced) * SpeechCleanup.frameSeconds >= needed
        }
    }
}
