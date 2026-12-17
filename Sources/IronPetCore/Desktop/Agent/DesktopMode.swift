import Foundation

/// Desktop mode: on after the shortcut, it listens across requests until the shortcut, Esc twice or the Off control turns it off. A call
/// or a meeting recording closes the microphone, and the mode resumes by itself when it ends. A locked screen closes nothing (see
/// `DesktopQuiet`). There is no idle timeout.
package struct DesktopMode: Equatable {
    package private(set) var isOn = false
    /// Why the microphone is closed while the mode is on ("a call", "a meeting recording"), or nil.
    package private(set) var suspendedFor: String?
    private var lastEsc: Date?

    package static let escWindow: TimeInterval = 1.5

    package init() {}

    /// The microphone may be open.
    package var listens: Bool { isOn && suspendedFor == nil }

    package mutating func turnOn() {
        isOn = true
        suspendedFor = nil
        lastEsc = nil
    }

    package mutating func turnOff() {
        isOn = false
        suspendedFor = nil
        lastEsc = nil
    }

    package enum Change: Equatable { case none, suspended(String), resumed }

    /// The reason the mic must be quiet now, or nil. Reports what changed.
    package mutating func quiet(_ reason: String?) -> Change {
        guard isOn else { return .none }
        if let reason, suspendedFor == nil {
            suspendedFor = reason
            return .suspended(reason)
        }
        if reason == nil, suspendedFor != nil {
            suspendedFor = nil
            return .resumed
        }
        return .none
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

/// What the agent says aloud. Simple fast-path actions stay silent.
package enum DesktopSpeechPolicy {
    package static func line(for result: DesktopAgentResult, speakReplies: Bool, quietReason: String? = nil) -> String? {
        guard speakReplies, quietReason == nil, !result.handedOver, !result.startedByChat, !result.path.lowercased().contains("fast path") else { return nil }
        switch result.kind {
        case .done, .failed: return result.summary.isEmpty ? nil : result.summary
        case .declined: return "Okay, cancelled."
        case .stopped, .ignored: return nil
        }
    }

    package static func question(_ text: String, speakReplies: Bool, quietReason: String? = nil) -> String? {
        speakReplies && quietReason == nil && !text.isEmpty ? text : nil
    }
}

/// Everything the app says aloud must never become a request, an early command, an interruption or an answer. The guard remembers each
/// spoken line with the time it played, and a sentence whose words mostly belong to a line that was playing when the sentence was heard
/// is its echo. One shared instance is fed by every voice player (the desktop agent's, the chat's read-aloud, spoken updates), so the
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
        lines.append(Line(id: id, words: Set(Self.tokens(text)), began: now, ended: nil))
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
        let score: Double
        if said.isEmpty { score = 1 } else {
            let words = playing.reduce(into: Set<String>()) { $0.formUnion($1.words) }
            score = Double(said.filter { Self.matches($0, words) }.count) / Double(said.count)
        }
        guard score >= Self.threshold else { return false }
        log(Self.logLine(path: path, score: score, at: to))
        return true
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
