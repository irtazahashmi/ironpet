import Foundation
import IronPetKit

/// Turns audio into text while the user is still talking. The Mac one decodes the whole clip with Parakeet v3.
package protocol DesktopLiveTranscribing: Sendable {
    /// The words in 16 kHz mono `samples` so far. Shorter than a second is padded by the caller's engine, not here.
    func transcribe(_ samples: [Float]) async throws -> String
}

/// A live transcriber behind `SpeechCleanup`: text the audio does not support (a made-up line on silence or room noise) comes back
/// empty, so the helper never sees it. The check is untimed, against the level of the whole clip.
package struct CleanedLiveTranscriber: DesktopLiveTranscribing {
    private let inner: any DesktopLiveTranscribing

    package init(_ inner: any DesktopLiveTranscribing) { self.inner = inner }

    package func transcribe(_ samples: [Float]) async throws -> String {
        let text = try await inner.transcribe(samples)
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)) }
        return SpeechCleanup.clean(text: text, samples: pcm, removeFillers: false)
    }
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

/// One spoken sentence, heard while the microphone is open and nothing is running.
///
/// It decodes the audio every 150 ms while the user talks, so the caption and the barge-in see the words as they come, and it hands the
/// sentence on once, after the end pause: the words stayed unchanged for `endPause` seconds (`DesktopEndPause.trailing` when the sentence
/// trails off). Nothing runs and no model request starts before that.
///
/// Every wait is measured in audio the session was fed, so a test drives the clock by feeding silence. `step()` is one turn of the
/// loop that `start()` runs every 15 ms.
@MainActor
package final class DesktopLiveSession {
    /// Silence after which the last decode counts as the finished words.
    package static let settleSilence = 0.15
    /// Audio between two decodes while the user talks (150 ms).
    package static let decodeInterval = 2_400

    package var transcriber: any DesktopLiveTranscribing
    package var timing: DesktopTiming
    package var now: () -> Date = { Date() }
    /// The end pause in seconds, read at every step so a change in Settings counts at once.
    package var endPause: () -> Double = { Config.DesktopControl.defaultAgentEndPauseSeconds }
    /// The words heard so far, for the caption.
    package var onCaption: (String) -> Void = { _ in }
    /// The first words of a sentence that are not the app's own voice. The chat's spoken reply stops here.
    package var onFirstWords: () -> Void = {}
    /// Every partial transcript with words, after the app's own voice is taken out: the text, whether it is a single word the voice
    /// just said, when the audio chunk that first held it began, and when its decode ended.
    package var onPartial: (_ text: String, _ echoLikely: Bool, _ chunkStart: Date, _ decodeEnd: Date) -> Void = { _, _, _, _ in }
    /// Called once when the microphone can stop.
    package var onSpeechEnd: () -> Void = {}
    /// The finished sentence and the time its words were first heard. It goes through the same checks as every sentence next
    /// (`DesktopAgent.hearGated`).
    package var onSentence: (String, Date) -> Void = { _, _ in }
    /// Called once when the session ends without a sentence: heard nothing, a stop word over the app's voice, or it was told to end.
    package var onFinish: (DesktopAgentResult) -> Void = { _ in }

    /// Desktop mode: a stretch with nothing said does not end the session. The silent audio is dropped and listening goes on, so the
    /// microphone is not reopened every few seconds and a long silence costs no memory.
    package var keepsListening = false

    /// What the app said aloud. Words of a line that was playing while they were heard are dropped with their audio.
    package var echo: DesktopEchoGuard?

    private var samples: [Float] = []
    private var level = DesktopSpeechLevel()
    private var text = ""
    /// How much audio `text` covers.
    private var textSamples = 0
    private var ended = false
    private var loop: Task<Void, Never>?
    private var heardWords = false
    private var firstWords: Date?
    /// Audio time of the last decode that gave other words than the one before.
    private var lastChangeAudio = 0.0
    private var waitedForEcho = false

    package init(transcriber: any DesktopLiveTranscribing, timing: DesktopTiming) {
        self.transcriber = transcriber
        self.timing = timing
    }

    /// Whether the session still listens. False once the speech ended, it was cancelled, or it finished.
    package var isListening: Bool { !ended }
    package var transcript: String { text }
    /// Listening, with no words heard and nobody speaking. A request of the chat may take the microphone's place.
    package var waitsForWords: Bool { !ended && text.isEmpty && !level.speaking && !heardWords }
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
    }

    /// The user pressed the shortcut again, or the microphone had to stop: take what was said as final.
    package func endNow() { level.force() }

    /// Drops everything: nothing is handed on and no result is reported.
    package func cancel() {
        ended = true
        loop?.cancel()
    }

    /// The audio so far was the app's own voice: start again with nothing heard.
    private func dropEcho() {
        samples = []
        textSamples = 0
        level = DesktopSpeechLevel()
        text = ""
        heardWords = false
        firstWords = nil
        lastChangeAudio = 0
        onCaption("")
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
        let silent = level.silentFor
        let needsSettle = silent >= Self.settleSilence && textSamples < min(settledAudio, samples.count)
        if needsSettle || (silent < Self.settleSilence && samples.count - textSamples >= Self.decodeInterval) {
            let count = samples.count
            let started = now()
            guard var heard = try? await transcriber.transcribe(samples) else { return }
            if ended { return }
            var echoLikely = false
            if let echo, !DesktopFastPath.normalize(heard).isEmpty {
                // His words said over the app's voice survive: only the words of the playing line are taken out. All of it being the
                // line's own words drops the audio.
                let partial = echo.partial(heard, from: now().addingTimeInterval(-audioSeconds - 0.5), to: now(), path: "live")
                if DesktopFastPath.normalize(partial.residual).isEmpty {
                    dropEcho()
                    return
                }
                heard = partial.residual
                echoLikely = partial.echoLikely
            }
            if !DesktopFastPath.normalize(heard).isEmpty {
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
            if DesktopFastPath.normalize(heard) != DesktopFastPath.normalize(text) { lastChangeAudio = Double(count) / 16_000 }
            if heard != text {
                text = heard
                if !heardWords, TranscriptCleanup.hasWords(heard) {
                    heardWords = true
                    firstWords = now()
                    onFirstWords()
                    timing.add("first words", since: timing.started, note: String(format: "at %.1f s of audio, decode took %.0f ms", Double(count) / 16_000, now().timeIntervalSince(started) * 1000))
                }
                onCaption(heard)
            }
        }
        // The end of the sentence also goes by words that stopped changing while sound goes on.
        let settled = silent >= Self.settleSilence && textSamples >= min(settledAudio, samples.count)
        if settled || (silent < Self.settleSilence && quiet >= Self.settleSilence) { considerEnding(quiet: quiet) }
        if audioSeconds > 30 { level.force() }
    }

    // MARK: The end of the sentence

    private func considerEnding(quiet: Double) {
        if DesktopFastPath.normalize(text).isEmpty {
            if quiet >= endPause() { end(.init(kind: .ignored, path: "ignored", summary: "Heard no request.")) }
            return
        }
        guard quiet >= DesktopEndPause.needed(pause: endPause(), trailsOff: DesktopClauses.trailsOff(text)) else { return }
        timing.add("speech ended", since: timing.started, note: String(format: "%.1f s audio, %.1f s of it silence at the end", audioSeconds, min(level.silentFor, audioSeconds)))
        timing.lastWord = now().addingTimeInterval(-min(level.silentFor, audioSeconds))
        let sentence = text
        let arrived = firstWords ?? now()
        stopListening()
        onSentence(sentence, arrived)
    }

    private func stopListening() {
        guard !ended else { return }
        ended = true
        loop?.cancel()
        onSpeechEnd()
    }

    private func end(_ result: DesktopAgentResult) {
        guard !ended else { return }
        timing.add("speech ended", since: timing.started, note: String(format: "%.1f s audio, %.1f s of it silence at the end", audioSeconds, min(level.silentFor, audioSeconds)))
        stopListening()
        onFinish(result)
    }
}
