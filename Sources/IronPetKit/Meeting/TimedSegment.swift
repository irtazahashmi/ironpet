import Foundation

/// A stretch of speech with times in seconds from the start of the audio that was sent.
public struct TimedSegment: Equatable, Sendable {
    public init(start: TimeInterval, end: TimeInterval, text: String, noSpeechProb: Double? = nil, avgLogprob: Double? = nil,
                reportedLanguage: DictationLanguage? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.noSpeechProb = noSpeechProb
        self.avgLogprob = avgLogprob
        self.reportedLanguage = reportedLanguage
    }

    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    /// Whisper's probability that the segment is not speech, when the server returns it.
    public var noSpeechProb: Double? = nil
    public var avgLogprob: Double? = nil
    /// The language the speech engine detected for this segment, when it reports one (Whisper does). `TranscriptCleanup` prefers it to
    /// detecting the language from the text.
    public var reportedLanguage: DictationLanguage? = nil
}
