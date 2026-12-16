import Foundation

/// Desktop mode: on after the shortcut, it listens across requests until the shortcut, Esc twice or the Off control turns it off. A call,
/// a meeting recording or a locked screen close the microphone, and the mode resumes by itself when they end. There is no idle timeout.
package struct DesktopMode: Equatable {
    package private(set) var isOn = false
    /// Why the microphone is closed while the mode is on ("a call", "a locked screen"), or nil.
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
    package static func line(for result: DesktopAgentResult, speakReplies: Bool) -> String? {
        guard speakReplies, !result.path.lowercased().contains("fast path") else { return nil }
        switch result.kind {
        case .done, .failed: return result.summary.isEmpty ? nil : result.summary
        case .declined: return "Okay, cancelled."
        case .stopped, .ignored: return nil
        }
    }

    package static func question(_ text: String, speakReplies: Bool) -> String? { speakReplies && !text.isEmpty ? text : nil }
}

/// The agent's own voice must never become a request, interrupt it or answer its question. While it speaks, and for a moment after, a
/// sentence whose words are mostly the words being spoken is its echo.
package struct DesktopEchoGuard {
    package static let tail: TimeInterval = 2
    private var words: Set<String> = []
    private var speaking = false
    private var endedAt: Date?

    package init() {}

    package mutating func began(_ text: String) {
        // Words of an earlier line must not widen what counts as an echo of this one.
        if !speaking { words = [] }
        words.formUnion(Self.tokens(text))
        speaking = true
        endedAt = nil
    }

    package mutating func ended(at now: Date) {
        speaking = false
        endedAt = now
    }

    package mutating func clear() {
        words = []
        speaking = false
        endedAt = nil
    }

    package var isSpeaking: Bool { speaking }

    /// The voice speaks, or spoke less than `tail` ago.
    package func isActive(at now: Date) -> Bool {
        speaking || endedAt.map { now.timeIntervalSince($0) <= Self.tail } == true
    }

    package func isEcho(_ heard: String, at now: Date) -> Bool {
        guard speaking || endedAt.map({ now.timeIntervalSince($0) <= Self.tail }) == true else { return false }
        let said = Self.tokens(heard)
        guard !said.isEmpty else { return true }
        let matching = said.filter { words.contains($0) }.count
        return Double(matching) / Double(said.count) >= 0.7
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
