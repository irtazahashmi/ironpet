import Foundation

/// Desktop mode: on after the shortcut, it listens across requests until the shortcut, Esc twice or the Off control turns it off. A call,
/// a meeting recording or a locked screen turn it off too, and it stays off after they end. There is no idle timeout.
package struct DesktopMode: Equatable {
    package private(set) var isOn = false
    private var lastEsc: Date?

    package static let escWindow: TimeInterval = 1.5

    package init() {}

    /// The microphone may be open.
    package var listens: Bool { isOn }

    package mutating func turnOn() {
        isOn = true
        lastEsc = nil
    }

    package mutating func turnOff() {
        isOn = false
        lastEsc = nil
    }

    package enum Change: Equatable { case none, off(String) }

    /// The reason the mic must be quiet now, or nil. A reason turns the mode off. A later nil does not turn it back on.
    package mutating func quiet(_ reason: String?) -> Change {
        guard isOn, let reason else { return .none }
        turnOff()
        return .off(reason)
    }

    package enum EscAction: Equatable { case stopTask, off }

    /// One Esc stops the task. A second within `escWindow` turns the mode off.
    package mutating func esc(at now: Date) -> EscAction {
        if let lastEsc, now.timeIntervalSince(lastEsc) <= Self.escWindow {
            turnOff()
            return .off
        }
        lastEsc = now
        return .stopTask
    }

    /// Whether an Esc at `now` would still count as the second one.
    package func escPending(at now: Date) -> Bool {
        lastEsc.map { now.timeIntervalSince($0) <= Self.escWindow } ?? false
    }
}

/// Everything the app says aloud must never become a request, an early command, an interruption or an answer. The guard remembers each
/// spoken line with the time it played, and a sentence whose words mostly belong to a line that was playing when the sentence was heard
/// is its echo. One shared instance is fed by every voice player (the chat's read-aloud, spoken updates), so the
/// microphone paths ask one place.
@MainActor
package final class DesktopEchoGuard {
    package static let shared = DesktopEchoGuard()
    /// How long after a line ends the room still returns it.
    package static let tail: TimeInterval = 2
    /// How long after the audio a transcript may arrive. Decoding and the wait for a sentence's end both come after the sound.
    package static let lag: TimeInterval = 1.5
    /// The share of a sentence's words that belong to what was spoken. Words are matched loosely, because a room and a speaker garble them.
    package static let threshold = 0.5
    private static let keep: TimeInterval = 60

    private struct Line {
        var id: UUID
        var words: Set<String>
        var ordered: [String]
        var first: String?
        var began: Date
        var ended: Date?
    }

    private var lines: [Line] = []

    /// One line per drop, without the words. The app writes it to its log.
    package var log: (String) -> Void = { _ in }

    package init() {}

    /// A line starts playing.
    @discardableResult
    package func began(_ text: String, at now: Date = Date()) -> UUID {
        lines.removeAll { ($0.ended ?? now).addingTimeInterval(Self.keep) < now }
        let id = UUID()
        lines.append(Line(id: id, words: Set(Self.tokens(text)), ordered: Self.tokens(text), first: Self.tokens(text).first, began: now, ended: nil))
        return id
    }

    /// The lines in `ids` stopped playing, or every open line when `ids` is nil.
    package func ended(_ ids: [UUID]? = nil, at now: Date = Date()) {
        for index in lines.indices where lines[index].ended == nil && (ids?.contains(lines[index].id) ?? true) { lines[index].ended = now }
    }

    package func clear() { lines = [] }

    package var isSpeaking: Bool { lines.contains { $0.ended == nil } }

    /// When the last line stopped playing, or nil when none did in the last minute.
    package var lastEnded: Date? { lines.compactMap(\.ended).max() }

    /// The voice speaks, or spoke less than `tail` ago.
    package func isActive(at now: Date) -> Bool { !overlapping(from: now, to: now).isEmpty }

    private func overlapping(from: Date, to: Date) -> [Line] {
        lines.filter { line in
            let end = line.ended.map { $0.addingTimeInterval(Self.tail) } ?? .distantFuture
            return line.began <= to && end >= from
        }
    }

    /// Whether `heard`, whose audio was heard between `from` and `to`, is the app's own voice. A drop writes one log line with the path,
    /// the share of matching words and the time, never the words.
    package func isEcho(_ heard: String, from: Date, to: Date, path: String) -> Bool {
        let playing = overlapping(from: from, to: to)
        guard !playing.isEmpty else { return false }
        let said = Self.tokens(heard)
        // A stop or wait word is never muted: a short sentence that reads as one is an echo only when a line playing starts with that word.
        // "Stop: you said stop." can be dropped; the user's "stop" over "Say stop to end it." is not.
        if said.count <= 3 {
            switch DesktopInterrupt.classify(heard) {
            case .stop, .wait: if !playing.contains(where: { $0.first == said.first }) { return false }
            default: break
            }
        }
        let score: Double
        if said.isEmpty { score = 1 } else {
            let words = playing.reduce(into: Set<String>()) { $0.formUnion($1.words) }
            score = Double(said.filter { Self.matches($0, words) }.count) / Double(said.count)
        }
        guard score >= Self.threshold else { return false }
        log(Self.logLine(path: path, score: score, at: to))
        return true
    }

    /// How far back the "words just said" window reaches for a single word that may be echo.
    package static let recentWindow: TimeInterval = 2

    /// What a transcript heard over the app's voice holds beyond the voice itself.
    package struct Partial: Equatable {
        /// The transcript without the words that belong to a playing line. Empty when all of it is the voice.
        package var residual: String
        /// A single word that the voice said in the last `recentWindow` seconds: probably the echo, so a stop waits for one more partial.
        package var echoLikely: Bool
    }

    /// Takes the words of the playing lines out of `heard` (in order, matched as loosely as `isEcho` does) and returns what is left.
    /// "Opened YouTube actually open Calendar" while "Opened YouTube." plays gives "actually open Calendar". A run of one word is
    /// not taken out unless it is the whole transcript: his first word may be a word the line also holds. A stop or wait word is
    /// kept unless a playing line starts with it.
    package func partial(_ heard: String, from: Date, to: Date, path: String) -> Partial {
        let playing = overlapping(from: from, to: to)
        guard !playing.isEmpty else { return Partial(residual: heard, echoLikely: false) }
        let pieces = heard.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var flat: [(piece: Int, token: String)] = []
        for (index, piece) in pieces.enumerated() { for token in Self.tokens(piece) { flat.append((index, token)) } }
        guard !flat.isEmpty else { return Partial(residual: "", echoLikely: false) }
        if flat.count <= 3 {
            switch DesktopInterrupt.classify(heard) {
            case .stop, .wait: if !playing.contains(where: { $0.first == flat[0].token }) { return Partial(residual: heard, echoLikely: false) }
            default: break
            }
        }
        var echo = [Bool](repeating: false, count: flat.count)
        for line in playing {
            var index = 0
            while index < flat.count {
                var best = (length: 0, real: 0)
                for start in line.ordered.indices where Self.matches(flat[index].token, [line.ordered[start]]) {
                    var length = 1
                    var real = 1
                    while index + length < flat.count, start + length < line.ordered.count {
                        let at = index + length
                        let wanted = start + length
                        if Self.matches(flat[at].token, [line.ordered[wanted]]) { length += 1; real += 1; continue }
                        // A short word the room garbled between two words that match: part of the echo.
                        if flat[at].token.count <= 4, at + 1 < flat.count, wanted + 1 < line.ordered.count,
                           Self.matches(flat[at + 1].token, [line.ordered[wanted + 1]]) { length += 2; real += 1; continue }
                        // The last word of the transcript, short and garbled, right after a run.
                        if at == flat.count - 1, flat[at].token.count <= 3, real >= 2 { length += 1 }
                        break
                    }
                    if real > best.real { best = (length, real) }
                }
                if best.real >= 2 { for k in 0..<best.length { echo[index + k] = true }; index += best.length } else { index += 1 }
            }
        }
        if flat.count == 1 {
            let recent = overlapping(from: to.addingTimeInterval(-Self.recentWindow), to: to)
            let words = recent.reduce(into: Set<String>()) { $0.formUnion($1.words) }
            return Partial(residual: heard, echoLikely: Self.matches(flat[0].token, words))
        }
        var drop = Set<Int>()
        for index in pieces.indices {
            let own = flat.indices.filter { flat[$0].piece == index }
            if own.isEmpty || own.allSatisfy({ echo[$0] }) { drop.insert(index) }
        }
        let kept = pieces.indices.filter { !drop.contains($0) }.map { pieces[$0] }.joined(separator: " ")
        if kept.isEmpty {
            log(Self.logLine(path: path, score: 1, at: to))
        }
        return Partial(residual: kept, echoLikely: false)
    }

    /// The words of `heard` that are not the voice's, see `partial`.
    package func residual(_ heard: String, from: Date, to: Date) -> String {
        partial(heard, from: from, to: to, path: "residual").residual
    }

    package func isEcho(_ heard: String, at now: Date, path: String = "hear") -> Bool {
        isEcho(heard, from: now.addingTimeInterval(-Self.lag), to: now, path: path)
    }

    package static func logLine(path: String, score: Double, at time: Date) -> String {
        String(format: "Desktop agent dropped its own voice: path %@, %.0f%% of the words matched, at %.1f", path, score * 100, time.timeIntervalSince1970.truncatingRemainder(dividingBy: 100_000))
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// A word of the sentence belongs to the line when it is one of its words, or, from four letters up, a near miss of one (one letter off
    /// in a short word, two in a long one, or the start of a longer word). Short words match exactly, because "add" and "and" are not the same.
    static func matches(_ word: String, _ words: Set<String>) -> Bool {
        if words.contains(word) { return true }
        guard word.count >= 4 else { return false }
        let limit = word.count >= 5 ? 2 : 1
        return words.contains { other in
            guard other.count >= 4 else { return false }
            if other.hasPrefix(word) || word.hasPrefix(other) { return true }
            guard abs(other.count - word.count) <= limit else { return false }
            return distance(Array(word), Array(other)) <= limit
        }
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = row
        }
        return previous[b.count]
    }
}
