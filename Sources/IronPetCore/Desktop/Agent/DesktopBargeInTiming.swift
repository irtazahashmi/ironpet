import Foundation

/// How long it took from the first word of the user to the end of the spoken reply. Parakeet gives no word times here, so the first
/// word counts from the start of the audio chunk in which a partial first held it, up to one decode interval (150 ms) early.
package struct DesktopBargeInTiming: Equatable {
    package var firstWord: Date
    package var decodeEnded: Date
    package var echoChecked: Date
    package var stopped: Date

    package init(firstWord: Date, decodeEnded: Date, echoChecked: Date, stopped: Date) {
        self.firstWord = firstWord
        self.decodeEnded = decodeEnded
        self.echoChecked = echoChecked
        self.stopped = stopped
    }

    private func ms(_ from: Date, _ to: Date) -> Int { Int((to.timeIntervalSince(from) * 1000).rounded()) }

    package var recognitionMs: Int { ms(firstWord, decodeEnded) }
    package var echoCheckMs: Int { ms(decodeEnded, echoChecked) }
    package var stopMs: Int { ms(echoChecked, stopped) }
    package var totalMs: Int { ms(firstWord, stopped) }

    /// The Helper log line. It holds no words.
    package var logLine: String {
        "Playback stopped by speech after \(totalMs) ms (recognition \(recognitionMs) ms, echo check \(echoCheckMs) ms, stop \(stopMs) ms)"
    }
}
