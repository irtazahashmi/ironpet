#if canImport(FluidAudio)
import FluidAudio
import Foundation

/// Groups Parakeet's tokens into sentence-sized segments, so a meeting transcript has times to line up with. A segment ends at
/// sentence punctuation or at a pause of more than 0.8 seconds. Without token times the whole text is one segment.
public enum ParakeetSegmenter {
    public static func segments(text: String, timings: [TokenTiming], duration: TimeInterval) -> [TimedSegment] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard !timings.isEmpty else { return [TimedSegment(start: 0, end: duration, text: trimmed)] }
        var result: [TimedSegment] = []
        var words = ""
        var start = timings[0].startTime
        var end = start
        func flush() {
            let line = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { result.append(TimedSegment(start: start, end: max(start, end), text: line)) }
            words = ""
        }
        for token in timings {
            if !words.isEmpty, token.startTime - end > 0.8 { flush() }
            if words.isEmpty { start = token.startTime }
            words += token.token.replacingOccurrences(of: "\u{2581}", with: " ")
            end = token.endTime
            if let last = token.token.last, ".?!".contains(last) { flush() }
        }
        flush()
        return result
    }
}
#endif
