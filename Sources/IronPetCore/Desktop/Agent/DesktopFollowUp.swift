import Foundation
import IronPetKit

/// What a spoken sentence means to a request that is already running: "stop", "wait", or anything else for the model.
package enum DesktopInterrupt {
    package enum Kind: Equatable {
        /// Stop now. `rest` is what comes after ("open the mail app instead"), or empty.
        case stop(rest: String)
        /// Pause now. `rest` is what comes after, or empty.
        case wait(rest: String)
        case none
        /// "try again", while the Failed capsule shows: the same as its button.
        case retry
    }

    /// Words after "stop" that only point at what to stop: "stop that", "stop it".
    package static let pointers: Set<String> = ["that", "it", "this", "everything", "please", "now"]
    package static let connectors: Set<String> = ["and", "then", "okay", "ok", "so", "please"]

    /// Only a sentence that starts with a word or phrase of the stop or wait list counts, as the whole sentence or at its start. The lists
    /// are `DesktopInterruptWords.current`. The sentence is cleaned of fillers first ("um, stop"), and phrases of up to four words match,
    /// longest first. Both lists empty means nothing is an interrupt.
    package static func classify(_ text: String, retryActive: Bool = false) -> Kind {
        let tokens = split(text)
        guard !tokens.isEmpty else { return .none }
        if retryActive, isRetry(tokens) { return .retry }
        let lists = DesktopInterruptWords.current
        guard !lists.isEmpty else { return .none }
        if let kind = match(tokens, lists) { return kind }
        let cleaned = split(SpeechCleanup.clean(text: text, samples: [], removeFillers: true))
        if cleaned != tokens, let kind = match(cleaned, lists) { return kind }
        // "um" is a filler only in English, and a short sentence does not say which language it is, so the cleanup keeps it. In front of
        // a stop or wait word it is the filler.
        let bare = Array(tokens.drop(while: TranscriptCleanup.isFillerToken))
        return bare.count < tokens.count && !bare.isEmpty ? (match(bare, lists) ?? .none) : .none
    }

    private static func split(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    }

    private static func match(_ tokens: [String], _ lists: DesktopInterruptWords.Lists) -> Kind? {
        for length in stride(from: min(DesktopInterruptWords.maxWords, tokens.count), through: 1, by: -1) {
            let head = DesktopFastPath.normalize(tokens[0..<length].joined(separator: " "))
            let isStop = lists.stopSet.contains(head)
            guard isStop || lists.waitSet.contains(head) else { continue }
            let rest = trimmed(Array(tokens[length...]))
            return isStop ? .stop(rest: rest) : .wait(rest: rest)
        }
        return nil
    }

    /// Words that only hold the helper back. With nothing running there is nothing to hold, so a sentence made of one of them is ignored
    /// and logged instead of starting a request. "pause", "stop" and "halt" are not here: with nothing running they usually mean the
    /// music or an app, so they start a request. Moving "wait" out of this set makes a lone "wait" start a request too.
    package static let idleIgnoredWords: Set<String> = ["wait", "hold on", "hang on", "hold up", "one second", "one sec",
                                                         "never mind", "nevermind", "forget it", "cancel"]

    /// True when the whole sentence is one of `idleIgnoredWords` (with politeness and pointer words dropped).
    package static func isLoneHoldOn(_ text: String) -> Bool {
        let lists = DesktopInterruptWords.current
        // A word he took out of both lists is not an interrupt, so it is no lone hold-on word either.
        func ignored(_ phrase: String) -> Bool { idleIgnoredWords.contains(phrase) && lists.contains(phrase) }
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map { DesktopFastPath.normalize(String($0)) }.filter { !$0.isEmpty }
        if ignored(words.joined(separator: " ")) { return true }
        let core = words.filter { !pointers.contains($0) && !connectors.contains($0) }
        return ignored(core.joined(separator: " "))
    }

    /// True when `classify` reads the sentence as a stop or wait word.
    package static func isInterruptWord(_ text: String) -> Bool {
        switch classify(text) {
        case .stop, .wait: return true
        case .none, .retry: return false
        }
    }

    private static let retryPhrases: Set<String> = ["try again", "retry", "try that again", "do it again", "please try again", "have another go", "give it another go"]

    /// The whole sentence, or its start ("try again please"), is a retry.
    private static func isRetry(_ tokens: [String]) -> Bool {
        let words = tokens.map { DesktopFastPath.normalize($0) }.filter { !$0.isEmpty }
        for length in [4, 3, 2, 1] where words.count >= length {
            if retryPhrases.contains(words[0..<length].joined(separator: " ")) {
                let rest = words[length...].filter { !["please", "now", "thanks", "thank", "you"].contains($0) }
                return rest.isEmpty
            }
        }
        return false
    }

    private static func trimmed(_ tokens: [String]) -> String {
        var rest = tokens
        while let first = rest.first {
            let word = DesktopFastPath.normalize(first)
            guard word.isEmpty || pointers.contains(word) || connectors.contains(word) else { break }
            rest.removeFirst()
        }
        return rest.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?"))
    }
}

/// What the agent did with a sentence the user said.
package enum DesktopHeard: Equatable {
    /// The request was stopped. A non-empty `rest` is the new request that follows.
    case stopped(rest: String)
    case paused
    /// The model reads it before its next step.
    case queued
    /// A yes or a no to the question that waits.
    case answered(Bool)
    /// Not for the agent: noise, a phantom transcript, a sentence the filter refused, or something unclear while a question waits.
    case ignored
    /// Nothing runs, so this is a new request.
    case request(String)
    /// "try again" while the Failed capsule shows.
    case retry
    /// An answer to the main agent. The app sends it, or says what to click.
    case toMain(DesktopMainAnswer)
    /// The new words replace the running task: it ends, and this is the new task.
    case replace(task: String)
    /// The words were heard and not delivered, with the reason ("too many at once; say it again.").
    case notSent(String)
}

/// A sentence the user said while a request ran, kept until the model reads it.
package struct DesktopSpoken: Equatable {
    package var text: String
    package var arrived: Date
}

/// One line for the log: how long the model took to see a mid-task message and what followed. The words are not written.
package enum DesktopMidTaskLog {
    package static func note(seenAfter ms: Double?, outcome: String) -> String {
        guard let ms else { return outcome }
        return String(format: "model saw it after %.0f ms, %@", ms, outcome)
    }
}

/// Whether the microphone stays open after the first sentence: during the run, for a few seconds after it, then it closes.
/// Esc, the shortcut and the x close it at once. The pill's sign follows `isOpen`.
package struct DesktopMicWindow {
    package static let grace: TimeInterval = 6

    /// Desktop mode: the mic stays open between requests with no grace, until `close()`.
    package var persistent = false
    private var closed = true
    private var running = false
    private var endedAt: Date?

    package init() {}

    package mutating func runStarted() {
        closed = false
        running = true
        endedAt = nil
    }

    package mutating func runEnded(at now: Date) {
        guard !closed else { return }
        running = false
        endedAt = now
    }

    /// Esc, the shortcut, the x, a meeting or quiet time.
    package mutating func close() {
        closed = true
        running = false
        endedAt = nil
    }

    /// `speaking`: words are being said right now, so the mic does not close in the middle of a sentence.
    package func isOpen(at now: Date, speaking: Bool = false) -> Bool {
        if closed { return false }
        if running || speaking || persistent { return true }
        guard let endedAt else { return false }
        return now.timeIntervalSince(endedAt) < Self.grace
    }
}

/// The one rule for when a spoken sentence is over, for every request: the words stay unchanged (or the sound stays silent) for the end
/// pause the user set in Settings. A sentence that trails off ("open the mail from") waits at least `trailing`.
package enum DesktopEndPause {
    /// The shortest wait after a sentence that trails off.
    package static let trailing = 1.5

    package static func needed(pause: Double, trailsOff: Bool) -> Double { trailsOff ? max(pause, trailing) : pause }
}

/// Cuts the open microphone into sentences. It uses one rule for every request: sound alone is not words, a sentence ends when its
/// words stay unchanged for the end pause (`DesktopEndPause.trailing` after a trailing "and"), and words that keep coming extend it.
/// `step()` is one turn of the loop that `start()` runs.
@MainActor
package final class DesktopFollowUpListener {
    private static let decodeInterval = 2_400

    /// The end pause in seconds, read at every step so a change in Settings counts at once.
    package var endPause: () -> Double = { Config.DesktopControl.defaultAgentEndPauseSeconds }

    private let transcriber: DesktopLiveTranscribing
    /// The optional "Only respond to my voice" check goes here. It always accepts today. A sentence it refuses is dropped.
    package var accepts: (String) -> Bool = { _ in true }
    /// A finished sentence, with the time its words were first heard.
    package var onSentence: (String, Date) -> Void = { _, _ in }
    /// "stop" or "wait" caught at the start of a sentence that is still being said.
    package var onEarly: (DesktopInterrupt.Kind) -> Void = { _ in }
    /// Whether a task runs. "stop" and "wait" are the helper's interrupt only then; with nothing running they are ordinary words.
    package var taskRunning: () -> Bool = { true }
    /// New words are being said (true) or the sentence ended (false). Sound with no words never sets it.
    package var onSpeaking: (Bool) -> Void = { _ in }
    package var now: () -> Date = { Date() }
    /// What the app said aloud. Words of a line that was playing while they were heard are dropped with their audio.
    package var echo: DesktopEchoGuard?

    package private(set) var speaking = false
    private var level = DesktopSpeechLevel()
    private var samples: [Float] = []
    private var text = ""
    private var textSamples = 0
    private var lastChange = 0.0
    private var firstWords: Date?
    private var earlyKind: DesktopInterrupt.Kind = .none
    private var earlyMatches = 0
    private var earlySent = false
    private var ended = false
    private var loop: Task<Void, Never>?

    package init(transcriber: DesktopLiveTranscribing) { self.transcriber = transcriber }

    package func feed(_ chunk: [Float]) {
        guard !ended else { return }
        samples += chunk
        level.add(chunk)
    }

    package func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while let self, !self.ended, !Task.isCancelled {
                await self.step()
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
        }
    }

    package func cancel() {
        ended = true
        loop?.cancel()
        loop = nil
        setSpeaking(false)
    }

    private var audioSeconds: Double { Double(samples.count) / 16_000 }

    private func setSpeaking(_ value: Bool) {
        guard speaking != value else { return }
        speaking = value
        onSpeaking(value)
    }

    private func reset() {
        level = DesktopSpeechLevel()
        samples = []
        text = ""
        textSamples = 0
        lastChange = 0
        firstWords = nil
        earlyKind = .none
        earlyMatches = 0
        earlySent = false
        setSpeaking(false)
    }

    package func step() async {
        guard !ended else { return }
        guard level.heard else {
            // Keep a short lead-in, so the start of a word is not cut off.
            if samples.count > 6_400 { samples.removeFirst(samples.count - 6_400) }
            return
        }
        let silent = level.silentFor
        let decodeDue = samples.count - textSamples >= Self.decodeInterval && (silent < 0.3 || textSamples < samples.count - Int(silent * 16_000) + 4_800)
        if decodeDue {
            let count = samples.count
            guard let heard = try? await transcriber.transcribe(samples), !ended else { return }
            // The app's own voice: forget this audio, so it is neither a sentence, an early "stop" nor a barge-in.
            if let echo, !DesktopFastPath.normalize(heard).isEmpty,
               AgentSpeechScreen(echo: echo).isOwnVoice(heard, from: now().addingTimeInterval(-audioSeconds - 0.5), to: now(), path: "follow-up") {
                reset()
                return
            }
            textSamples = count
            if DesktopFastPath.normalize(heard) != DesktopFastPath.normalize(text) {
                lastChange = Double(count) / 16_000
                text = heard
                if firstWords == nil, !DesktopFastPath.normalize(heard).isEmpty { firstWords = now() }
            }
            setSpeaking(!DesktopFastPath.normalize(text).isEmpty)
            catchEarly()
        }
        let quiet = max(silent, DesktopFastPath.normalize(text).isEmpty ? 0 : audioSeconds - lastChange)
        let needed = DesktopEndPause.needed(pause: endPause(), trailsOff: DesktopClauses.trailsOff(text))
        let decodedToTheEnd = textSamples >= samples.count - Int(min(silent, audioSeconds) * 16_000) + 4_800 || textSamples >= samples.count
        if DesktopFastPath.normalize(text).isEmpty {
            // Only sound, no words: nothing to say, and nothing is held for it.
            if silent >= 1.0 || audioSeconds > 12 { reset() }
            return
        }
        guard quiet >= needed, decodedToTheEnd || silent < 0.3 else { return }
        let sentence = text
        let arrived = firstWords ?? now()
        reset()
        // The words may have been decoded after the voice stopped, so the last check goes by when they were first heard.
        if let echo, AgentSpeechScreen(echo: echo).isOwnVoice(sentence, from: arrived.addingTimeInterval(-DesktopEchoGuard.lag), to: now(), path: "follow-up end") { return }
        if accepts(sentence) { onSentence(sentence, arrived) }
    }

    /// "stop" or "wait" at the start of the sentence, seen in two decodes in a row, acts before the sentence is over.
    private func catchEarly() {
        guard taskRunning() else { earlyKind = .none; earlyMatches = 0; return }
        let kind = DesktopInterrupt.classify(text)
        guard kind != .none else { earlyKind = .none; earlyMatches = 0; return }
        let same: Bool
        switch (kind, earlyKind) {
        case (.stop, .stop), (.wait, .wait): same = true
        default: same = false
        }
        earlyMatches = same ? earlyMatches + 1 : 1
        earlyKind = kind
        if earlyMatches >= 2, !earlySent {
            earlySent = true
            onEarly(kind)
        }
    }
}
