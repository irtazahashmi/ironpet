import Foundation
import IronPetKit

/// Turns audio into text while the user is still talking. The Mac one decodes the whole clip with Parakeet v3.
package protocol DesktopLiveTranscribing: Sendable {
    /// The words in 16 kHz mono `samples` so far. Shorter than a second is padded by the caller's engine, not here.
    func transcribe(_ samples: [Float]) async throws -> String
}

/// Holds the actions of a model request that started before the user was certainly done. The request runs, but each tool call waits
/// in `wait` until the live session releases the gate. A dropped gate ends the wait with false, so those actions never run.
// @unchecked Sendable: every field is read and written only while holding `lock`.
package final class DesktopActionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isReleased = false
    private var isDropped = false

    /// How long `wait` holds a tool call: a session that ends without a word to the gate must not leave the agent on it forever.
    package static let defaultLimit: TimeInterval = 5
    package let limit: TimeInterval

    package init(limit: TimeInterval = DesktopActionGate.defaultLimit) { self.limit = limit }

    package var released: Bool { lock.withLock { isReleased } }
    package var dropped: Bool { lock.withLock { isDropped } }

    package func release() { lock.withLock { isReleased = true } }
    package func drop() { lock.withLock { isDropped = true } }

    /// Waits until the gate is released (true), or dropped, or the limit passed (false).
    package func wait() async -> Bool {
        let began = Date()
        while true {
            let state = lock.withLock { (isReleased, isDropped) }
            if state.1 { return false }
            if state.0 { return true }
            if Task.isCancelled || Date().timeIntervalSince(began) >= limit { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Splits a spoken request into commands: "open the browser and go to apple.com".
package enum DesktopClauses {
    private static let separator = try! NSRegularExpression(
        pattern: #"(?:[,;.!?]\s+|\s+)(?:and then|and|then)\s+|[,;.!?]\s+"#, options: .caseInsensitive)
    private static let filler: Set<String> = ["okay", "ok", "so", "now", "um", "uh", "hey", "yes", "and", "then", "please", "well", "alright"]

    package static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var from = text.startIndex
        for match in separator.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            parts.append(String(text[from..<range.lowerBound]))
            from = range.upperBound
        }
        parts.append(String(text[from...]))
        return parts.filter { let normal = DesktopFastPath.normalize($0); return !normal.isEmpty && !filler.contains(normal) }
    }

    /// The speaker stopped in the middle of a sentence: "open the browser and", "go to".
    package static func trailsOff(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix(",") { return true }
        let last = DesktopFastPath.normalize(trimmed).split(separator: " ").last.map(String.init) ?? ""
        return ["and", "then", "to", "the", "a", "an", "in", "on", "at", "with", "for", "of", "called", "named", "open", "um", "uh"].contains(last)
    }
}

/// Loudness of the microphone: is someone talking, and how long has it been quiet. Time here is audio time, counted in samples, so
/// a test feeds chunks and the clock follows.
package struct DesktopSpeechLevel {
    package private(set) var heard = false
    package private(set) var silentFor: Double = 0
    package private(set) var forced = false
    private var loudFor: Double = 0
    private var peak: Float = 0

    package init() {}

    /// Talking right now. A single click or knock is too short to count.
    package var speaking: Bool { loudFor >= 0.06 && silentFor == 0 }

    package func silence(atLeast seconds: Double) -> Bool { forced || silentFor >= seconds }
    package mutating func force() { forced = true }

    package mutating func add(_ chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sum: Float = 0
        for value in chunk { sum += value * value }
        let rms = (sum / Float(chunk.count)).squareRoot()
        let seconds = Double(chunk.count) / 16_000
        // Silence is measured against how loud the speech was, so music or a noisy room still lets the request end.
        if rms > max(0.015, peak * 0.2) {
            loudFor += seconds
            peak = max(peak, rms)
            if loudFor >= 0.06 { heard = true; silentFor = 0 } else { silentFor += seconds }
        } else {
            loudFor = 0
            silentFor += seconds
        }
    }
}

/// One spoken request, handled while it is being spoken.
///
/// - A command that is finished and easy to undo runs while the user is still talking.
/// - After a short pause the model request starts, with its actions held back.
/// - After a longer pause the request is final and the held actions run. If the user talks on before that, the early request is dropped.
///
/// Every wait is measured in audio the session was fed, so a test drives the clock by feeding silence. `step()` is one turn of the
/// loop that `start()` runs every 15 ms.
@MainActor
package final class DesktopLiveSession {
    /// Silence after which a known command runs even if it is not safe to run early.
    package static let knownSilence = 0.35
    /// Silence after which the model starts early.
    package static let guessSilence = 0.25
    /// Silence that ends a request for the model.
    package static let finalSilence = 0.8
    /// The same, when the sentence trails off ("open the browser and").
    package static let trailingSilence = 1.5
    /// Silence after which the last decode counts as the finished words.
    package static let settleSilence = 0.15
    /// Starts the note a request carries about the commands that already ran while the user talked.
    package static let alreadyDoneMarker = "\n(ironpet already did this while the user was speaking, do not repeat it: "
    /// Audio between two decodes while the user talks (150 ms).
    package static let decodeInterval = 2_400

    package var transcriber: any DesktopLiveTranscribing
    package var timing: DesktopTiming
    package var now: () -> Date = { Date() }
    /// The calls for a clause when it is a fast-path phrase.
    package var parseFast: (String) -> [DesktopToolCall]?
    /// Runs the calls of a finished clause on the desktop. Returns the first failure, or nil.
    package var runEarly: ([DesktopToolCall]) async -> String? = { _ in nil }
    /// Starts the model request with its actions behind `gate`, and returns how it ended. The text is the whole request.
    package var startRequest: (String, DesktopActionGate) async -> DesktopAgentResult = { _, _ in DesktopAgentResult(kind: .failed, path: "error", summary: "No model.") }
    /// Stops the model request that is running, when the user talked on.
    package var cancelRequest: () -> Void = {}
    /// The words heard so far, for the caption.
    package var onCaption: (String) -> Void = { _ in }
    /// The first words of a sentence that are not the app's own voice. The chat's spoken reply stops here.
    package var onFirstWords: () -> Void = {}
    /// Every partial transcript with words, after the app's own voice is taken out: the text, whether it is a single word the voice
    /// just said, when the audio chunk that first held it began, and when its decode ended.
    package var onPartial: (_ text: String, _ echoLikely: Bool, _ chunkStart: Date, _ decodeEnd: Date) -> Void = { _, _, _, _ in }
    /// Whether the words so far answer a question of the main agent, such as a lone "yes". Such a sentence is no request: it ends the
    /// session at the final pause, with no model request, and `onAnswer` gets it.
    package var isAnswer: (String) -> Bool = { _ in false }
    /// The sentence that answers the main agent's question.
    package var onAnswer: (String) -> Void = { _ in }
    /// Called once when the microphone can stop.
    package var onSpeechEnd: () -> Void = {}
    /// Called once with how the request ended.
    package var onFinish: (DesktopAgentResult) -> Void = { _ in }

    /// Desktop mode: a stretch with nothing said does not end the session. The silent audio is dropped and listening goes on, so the
    /// microphone is not reopened every few seconds and a long silence costs no memory.
    package var keepsListening = false

    /// What the app said aloud. Words of a line that was playing while they were heard are dropped with their audio, before they can
    /// start an early command or a request.
    package var echo: DesktopEchoGuard?

    private var samples: [Float] = []
    private var level = DesktopSpeechLevel()
    private var text = ""
    /// How much audio `text` covers.
    private var textSamples = 0
    private var previousClauses: [String] = []
    private var ran: [(clause: String, calls: [DesktopToolCall])] = []
    private var busy = false
    private var earlyError: String?
    private var ended = false
    private var guess: Guess?
    private var loop: Task<Void, Never>?
    private var heardWords = false
    private var firstActionNoted = false
    /// Audio time of the last decode that gave other words than the one before.
    private var lastChangeAudio = 0.0
    /// How many early requests were dropped, written as one log line when the session ends.
    private var droppedCount = 0
    private var droppedLogged = false
    private var waitedForEcho = false

    /// A model request started before the user was certainly done.
    private final class Guess {
        let text: String
        let gate = DesktopActionGate()
        var confirmed = false
        var dropped = false
        var task: Task<Void, Never>?
        init(text: String) { self.text = text }
    }

    /// False for calls that must wait for the user to finish, such as open_app on a name that is the start of another app's name.
    package var canRunEarly: ([DesktopToolCall]) -> Bool = { _ in true }

    package init(transcriber: any DesktopLiveTranscribing, timing: DesktopTiming, parseFast: @escaping (String) -> [DesktopToolCall]?) {
        self.transcriber = transcriber
        self.timing = timing
        self.parseFast = parseFast
    }

    /// Whether the session still listens. False once the speech ended, the request was cancelled, or it finished.
    package var isListening: Bool { !ended }
    package var transcript: String { text }
    /// Listening, with no words heard and nobody speaking. A request of the chat may take the microphone's place.
    package var waitsForWords: Bool { !ended && text.isEmpty && guess == nil && !level.speaking && !heardWords }
    private var audioSeconds: Double { Double(samples.count) / 16_000 }

    /// How long nothing new was said. It is the silence, or the time the decoded words have stayed the same, whichever is longer, so
    /// steady background sound cannot hold a finished sentence open, while words that keep coming still extend it.
    private var quietFor: Double {
        if level.forced { return 99 }
        return max(level.silentFor, heardWords ? max(0, audioSeconds - lastChangeAudio) : 0)
    }

    package func start() {
        loop = Task { [weak self] in
            while let self, !self.ended, !Task.isCancelled {
                await self.step()
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
        }
    }

    package func feed(_ chunk: [Float]) {
        guard !ended else { return }
        samples += chunk
        level.add(chunk)
        // Loudness alone never drops the early request: a clap, a fan or music is sound, not words. A new decode with other words does.
    }

    /// The user pressed the shortcut again, or the microphone had to stop: take what was said as final.
    package func endNow() { level.force() }

    /// Drops everything: nothing more runs and no result is reported.
    package func cancel() {
        ended = true
        loop?.cancel()
        if let guess { drop(guess) }
        logDrops()
    }

    private func drop(_ guess: Guess) {
        guard !guess.confirmed else { return }
        guess.dropped = true
        guess.gate.drop()
        guess.task?.cancel()
        if self.guess === guess {
            self.guess = nil
            cancelRequest()
            droppedCount += 1
        }
    }

    /// The audio so far was the app's own voice: start again with nothing heard, and drop a request that began on it.
    private func dropEcho() {
        if let guess { drop(guess) }
        samples = []
        textSamples = 0
        level = DesktopSpeechLevel()
        text = ""
        previousClauses = []
        heardWords = false
        lastChangeAudio = 0
        onCaption("")
    }

    /// One line for all the drops. The system log cuts a long entry, and the total is what shows how often the early request was wasted.
    private func logDrops() {
        guard droppedCount > 0, !droppedLogged else { return }
        droppedLogged = true
        timing.add("early model request dropped", ms: 0, note: "\(droppedCount) time\(droppedCount == 1 ? "" : "s"), you kept talking")
    }

    // MARK: One turn

    package func step() async {
        guard !ended else { return }
        if !level.heard {
            if level.forced { end(.init(kind: .ignored, path: "ignored", summary: "Heard no request.")) }
            else if audioSeconds > 6 {
                if keepsListening {
                    samples = []
                    textSamples = 0
                    level = DesktopSpeechLevel()
                } else {
                    end(.init(kind: .ignored, path: "ignored", summary: "Heard no request."))
                }
            }
            return
        }
        let quiet = quietFor
        let speechEnd = samples.count - Int(min(level.silentFor, audioSeconds) * 16_000)
        // Decode every 150 ms while talking, and once more when a pause starts.
        let settledAudio = speechEnd + Int(Self.settleSilence * 16_000)
        // The decode schedule follows the sound itself; `quiet` also counts time with unchanged words, which does not need a decode.
        let silent = level.silentFor
        let needsSettle = silent >= Self.settleSilence && textSamples < min(settledAudio, samples.count)
        if needsSettle || (silent < Self.settleSilence && samples.count - textSamples >= Self.decodeInterval) {
            let count = samples.count
            let started = now()
            guard var heard = try? await transcriber.transcribe(samples) else { return }
            if ended { return }
            var echoLikely = false
            if let echo, !DesktopFastPath.normalize(heard).isEmpty, ran.isEmpty {
                // His words said over the app's voice survive: only the words of the playing line are taken out. All of it being the
                // line's own words drops the audio, as before.
                let partial = echo.partial(heard, from: now().addingTimeInterval(-audioSeconds - 0.5), to: now(), path: "live")
                if DesktopFastPath.normalize(partial.residual).isEmpty {
                    dropEcho()
                    return
                }
                heard = partial.residual
                echoLikely = partial.echoLikely
            }
            if !DesktopFastPath.normalize(heard).isEmpty, ran.isEmpty {
                // The barge-in sees every partial, so a spoken line stops at his first word.
                let decodeEnd = now()
                onPartial(heard, echoLikely, started.addingTimeInterval(-Double(Self.decodeInterval) / 16_000), decodeEnd)
                if echo?.isActive(at: decodeEnd) == true {
                    switch DesktopInterrupt.classify(heard) {
                    case .stop, .wait:
                        end(.init(kind: .ignored, path: "stop word", summary: "Stopped the spoken reply."))
                        return
                    default: break
                    }
                }
            }
            textSamples = count
            // A single word that the voice just said waits for one more partial, before it counts as his first word.
            if echoLikely, !waitedForEcho {
                waitedForEcho = true
                return
            }
            if !echoLikely { waitedForEcho = false }
            previousClauses = DesktopClauses.split(text)
            if DesktopFastPath.normalize(heard) != DesktopFastPath.normalize(text) {
                lastChangeAudio = Double(count) / 16_000
                // Other words than the early request was started with: it was for a sentence that is not the one being said.
                if let guess, DesktopFastPath.normalize(heard) != DesktopFastPath.normalize(guess.text) { drop(guess) }
            }
            if heard != text {
                text = heard
                if !heardWords, TranscriptCleanup.hasWords(heard) {
                    heardWords = true
                    onFirstWords()
                    timing.add("first words", since: timing.started, note: String(format: "at %.1f s of audio, decode took %.0f ms", Double(count) / 16_000, now().timeIntervalSince(started) * 1000))
                }
                onCaption(heard)
            }
        }
        // Early commands go by real silence only. The end of the request also goes by words that stopped changing while sound goes on.
        let settled = silent >= Self.settleSilence && textSamples >= min(settledAudio, samples.count)
        advance(settled: settled)
        if settled || (silent < Self.settleSilence && quiet >= Self.settleSilence) { considerEnding(quiet: quiet) }
        if audioSeconds > 30 { level.force() }
    }

    // MARK: Commands that run while the user talks

    /// Runs the next command if it is finished. One at a time, in order.
    private func advance(settled: Bool) {
        let clauses = DesktopClauses.split(text)
        guard !busy, matchesRan(clauses), clauses.count > ran.count else { return }
        let index = ran.count
        let clause = clauses[index]
        let isLast = index == clauses.count - 1
        // Finished means more words follow it and two decodes in a row agree, or the user paused.
        let stable = previousClauses.indices.contains(index) && DesktopFastPath.normalize(previousClauses[index]) == DesktopFastPath.normalize(clause)
        let finished = settled || (stable && !isLast)
        // A clause that looks like sending, deleting or paying goes to the model, which asks first.
        guard DesktopConfirmation.riskyWord(in: clause) == nil, let calls = parseFast(clause) else { return }
        // Typing waits for the final transcript: a pause in dictation would type half a sentence.
        if calls.contains(where: { $0.name == "type_text" }) { return }
        // "again" inside a longer sentence means something else.
        if clauses.count > 1, DesktopFastPath.isAgain(clause) { return }
        let known = settled && level.silence(atLeast: Self.knownSilence)
        guard known || (finished && calls.allSatisfy(Self.safeEarly) && canRunEarly(calls)) else { return }
        run(clause, calls)
    }

    /// Actions that are easy to undo, so a misheard word costs little.
    private static func safeEarly(_ call: DesktopToolCall) -> Bool {
        switch call.name {
        case "open_app", "open_url", "scroll": return true
        case "key": return ["cmd+t", "ctrl+tab", "ctrl+shift+tab", "cmd+[", "cmd+]"].contains(call.args["combo"] as? String ?? "")
        default: return false
        }
    }

    private func matchesRan(_ clauses: [String]) -> Bool {
        guard clauses.count >= ran.count else { return false }
        return zip(ran, clauses).allSatisfy { DesktopFastPath.normalize($0.clause) == DesktopFastPath.normalize($1) }
    }

    private func run(_ clause: String, _ calls: [DesktopToolCall]) {
        if let guess { drop(guess) }
        busy = true
        ran.append((clause, calls))
        noteFirstAction()
        Task { [weak self] in
            let error = await self?.runEarly(calls)
            guard let self else { return }
            if let error, earlyError == nil { earlyError = error }
            busy = false
        }
    }

    private func noteFirstAction() {
        guard !firstActionNoted else { return }
        firstActionNoted = true
        if level.speaking || level.silentFor < Self.settleSilence {
            timing.add("first early action", since: timing.started, note: "while you were talking")
        } else {
            timing.add("first early action", since: timing.started, note: String(format: "%.0f ms after your last word so far", level.silentFor * 1000))
        }
    }

    // MARK: The end of the request

    private func considerEnding(quiet: Double) {
        guard !busy else { return }
        // "yes" to the main agent's question: no request starts for it, and no early model request waits for the pause.
        if ran.isEmpty, !DesktopFastPath.normalize(text).isEmpty, isAnswer(text) {
            if let guess { drop(guess) }
            if quiet >= Self.finalSilence {
                let answer = text
                end(.init(kind: .ignored, path: "answer", summary: "Answered the main agent."))
                onAnswer(answer)
            }
            return
        }
        let clauses = DesktopClauses.split(text)
        if clauses.isEmpty {
            if quiet >= Self.finalSilence { end(.init(kind: .ignored, path: "ignored", summary: "Heard no request.")) }
            return
        }
        let trails = DesktopClauses.trailsOff(text)
        if matchesRan(clauses), clauses.count == ran.count, !trails {
            // Everything has run, so waiting longer for more words costs nothing.
            if quiet >= Self.finalSilence {
                let actions = ran.flatMap(\.calls).map(\.name)
                if let earlyError {
                    end(.init(kind: .failed, path: "live, no model call", summary: earlyError, actions: actions))
                } else {
                    end(.init(kind: .done, path: "live, no model call", summary: "Done.", actions: actions))
                }
            }
            return
        }
        // A known command that is not safe early waits for knownSilence in advance(), and the model must not start before it ran.
        if let next = matchesRan(clauses) ? clauses[ran.count] : nil, DesktopConfirmation.riskyWord(in: next) == nil,
           parseFast(next) != nil, !(clauses.count > 1 && DesktopFastPath.isAgain(next)), level.silentFor < Self.knownSilence + 0.2 { return }
        // Sound alone starts the early request later than silence does: the words have to stay the same a little longer first.
        if max(level.silentFor, quiet - 0.3) >= Self.guessSilence, guess == nil { startGuess() }
        if quiet >= (trails ? Self.trailingSilence : Self.finalSilence), let guess, !guess.confirmed {
            timing.add("speech ended", since: timing.started, note: String(format: "%.1f s audio, %.1f s of it silence at the end", audioSeconds, min(level.silentFor, audioSeconds)))
            timing.lastWord = now().addingTimeInterval(-min(level.silentFor, audioSeconds))
            stopListening()
            guess.confirmed = true
            guess.gate.release()
            timing.add("held actions released", since: timing.started, note: trails ? "after the longer pause, the sentence trails off" : "after the final pause")
        }
    }

    private func startGuess() {
        let guess = Guess(text: text)
        self.guess = guess
        timing.add("model start", since: timing.started, note: String(format: "%.0f ms after you stopped talking, actions held", min(level.silentFor, audioSeconds) * 1000))
        var request = guess.text
        if !ran.isEmpty {
            let did = ran.flatMap(\.calls).map { call in ([call.name] + call.args.keys.sorted().map { "\(call.args[$0] ?? "")" }).joined(separator: " ") }.joined(separator: "; ")
            request += "\(Self.alreadyDoneMarker)\(did))"
        }
        let started = request
        guess.task = Task { [weak self] in
            guard let self else { return }
            let result = await startRequest(started, guess.gate)
            if guess.dropped || ended && !guess.confirmed { return }
            end(result, force: true)
        }
    }

    private func stopListening() {
        guard !ended else { return }
        ended = true
        loop?.cancel()
        onSpeechEnd()
    }

    private func end(_ result: DesktopAgentResult, force: Bool = false) {
        defer { logDrops() }
        if !force {
            guard !ended else { return }
            timing.add("speech ended", since: timing.started, note: String(format: "%.1f s audio, %.1f s of it silence at the end", audioSeconds, min(level.silentFor, audioSeconds)))
            stopListening()
            // A session that ends without confirming its early request gives that request no go-ahead: drop the gate here, in the one
            // place every end passes, so the agent never waits on it.
            if let guess, !guess.confirmed { drop(guess) }
        }
        onFinish(result)
    }
}
