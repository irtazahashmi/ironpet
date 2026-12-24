import Foundation
import IronPetKit

/// The wake phrase's open microphone, lent to one recording. Samples arrive on the microphone's thread. `giveBack()` ends the loan
/// from any thread, and the listener then handles its microphone's events again.
package final class MicLoan: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: (@Sendable ([Int16], Float) -> Void)?
    private var failure: (@Sendable (String) -> Void)?
    private var pending: [([Int16], Float)] = []
    private var returned = false
    fileprivate var onReturn: (@Sendable () -> Void)?

    /// Sets where the samples go. Samples that arrived before this call are delivered first, so the start of the recording is kept.
    package func attach(samples: @escaping @Sendable ([Int16], Float) -> Void, failure: @escaping @Sendable (String) -> Void) {
        lock.lock()
        self.samples = samples
        self.failure = failure
        let early = pending
        pending = []
        lock.unlock()
        for (chunk, level) in early { samples(chunk, level) }
    }

    fileprivate func deliver(_ chunk: [Int16], _ level: Float) {
        lock.lock()
        guard !returned else { lock.unlock(); return }
        guard let samples else { pending.append((chunk, level)); lock.unlock(); return }
        lock.unlock()
        samples(chunk, level)
    }

    fileprivate func fail(_ message: String) {
        lock.lock(); let failure = failure; lock.unlock()
        failure?(message)
    }

    /// Ends the loan. Safe to call again.
    package func giveBack() {
        lock.lock()
        guard !returned else { lock.unlock(); return }
        returned = true
        samples = nil
        failure = nil
        pending = []
        let done = onReturn
        onReturn = nil
        lock.unlock()
        done?()
    }
}

/// Waits for "Hey <pet name>" or "Hey <companion>" with the microphone open. The first starts a spoken conversation and the second
/// Waits for "Hey <pet name>" or "Hey <companion>" with the microphone open. The first starts a spoken conversation and the second
/// turns desktop mode on.
///
/// Everything happens on this Mac. The microphone's own voice-activity cutter finds utterances, and only those go to `transcribe`,
/// which the app points at the on-device speech model, so a quiet room costs nothing. The audio stays in memory: nothing is
/// written to a file, and no server sees it. Nothing leaves the Mac before the phrase is heard, and what follows the phrase goes
/// wherever a spoken message goes anyway.
///
/// While a call or a meeting recording is on, or the screen is locked, the microphone is closed and nothing can wake the pet.
/// Listening resumes by itself.
@MainActor
package final class WakeWordListener: ObservableObject {
    package enum Status: Equatable {
        /// Switched off; the microphone is closed.
        case off
        /// Opening the microphone.
        case starting
        /// The microphone is open and waiting for the phrase.
        case waiting
        /// Closed for now because of `reason` ("a call", "a locked screen"); resumes on its own.
        case paused(String)
        /// A spoken conversation started by the phrase is running, so the microphone belongs to it.
        case inConversation
        /// Cannot listen until the user changes something, such as the microphone permission or the speech model.
        case unavailable(String)
    }

    @Published package private(set) var status: Status = .off {
        didSet { if status != oldValue { onStatusChange(status) } }
    }
    /// The last utterance the speech model heard while waiting, matched or not. Settings shows it when the debug setting is on.
    @Published package private(set) var lastHeard: String?

    /// Called on every change of `status`. The app logs it.
    package var onStatusChange: (Status) -> Void = { _ in }
    /// Called for every transcribed utterance with whether it opened with the phrase. The app logs it, with the text marked private.
    package var onHeard: (_ text: String, _ matched: Bool) -> Void = { _, _ in }

    /// The pet's name now, or nil while "Hey <pet name>" is off. Read for every utterance so a rename applies without a restart.
    package var petName: () -> String? = { nil }
    /// The desktop companion's name now, or nil while "Hey <companion>" is off. Read for every utterance, so a change of companion
    /// applies without a restart.
    package var desktopName: () -> String? = { nil }
    package var microphoneAllowed: () async -> Bool = { false }
    /// Why the pet must not listen ("a call", "a locked screen"), or nil.
    package var quietReason: () -> String? = { nil }
    package var makeMic: () -> ConversationListening = { UnsupportedConversationMic() }
    /// Why detection cannot work yet (the on-device speech model is not downloaded), or nil. Checked before the microphone opens,
    /// so the system's microphone indicator never lights for a feature that cannot hear.
    package var unavailableReason: () -> String? = { nil }
    /// Whether a spoken conversation is running that the phrase did not start, such as one from the shortcut. It owns the microphone.
    package var conversationActive: () -> Bool = { false }
    /// Turns an utterance into text without a server. Throws when the on-device model is not ready.
    package var transcribe: (Data) async throws -> String = { _ in throw OnDeviceSpeechError.notSetUp }
    /// Called when an utterance was too long to transcribe, with its length and its peak and average loudness in dB. It carries no
    /// text, since nothing was transcribed. The app logs it.
    package var onDroppedForLength: (_ seconds: TimeInterval, _ peakDB: Double, _ averageDB: Double) -> Void = { _, _, _ in }
    /// The phrase was heard. `target` says which one. `rest` is what came after it in the same breath, or "". The microphone is already
    /// closed. When the target cannot start (desktop mode refuses), the receiver calls `conversationEnded()` to listen again.
    package var onWake: (_ target: WakePhrase.Target, _ rest: String) -> Void = { _, _ in }
    package var quietCheckInterval: TimeInterval = 2

    /// Utterances shorter than this are a cough or a click, and longer ones are a conversation in the room, not a command.
    package var speechLimits: ClosedRange<TimeInterval> = 0.4...15

    private var mic: ConversationListening?
    /// The loan in progress. While it runs the listener ignores its microphone's events, and anything that would close the
    /// microphone waits until the loan ends.
    private var loan: MicLoan?
    /// The microphone said it failed while lent. Applied when the loan ends.
    private var failedWhileLent: String?
    /// The loan ended in the middle of an utterance, whose rest is the recording's and not the user talking to the pet.
    private var midUtterance = false
    private var droppingTail = false
    private var conversationWhileLent = false
    private var enabled = false
    private var starting = false
    private var pieces: [Data] = []
    private var queue: [Data] = []
    private var recognizing: Task<Void, Never>?
    private var quietWatch: Task<Void, Never>?
    /// Bumped whenever listening closes, so a transcription that was overtaken drops its result.
    private var generation = 0

    package init() {}

    /// Turns listening on or off, to follow `Config.voiceMode.wakeWord`. Safe to call again with the same value.
    package func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        // A lent microphone stays open until the recording is done. `reconcile` applies the change then.
        if loan != nil { return }
        if on { open() } else { close(to: .off) }
    }

    /// Lends the open microphone to a recording, so a voice note or dictation opens no second microphone. Returns nil unless the
    /// listener is `.waiting` with its microphone open and able to share samples. The caller attaches its handlers to the loan and
    /// ends it with `giveBack()`. The wake phrase cannot fire during the loan.
    package func lendMic() -> MicLoan? {
        guard enabled, status == .waiting, loan == nil, let observable = mic as? SampleObservable else { return nil }
        let lent = MicLoan()
        loan = lent
        pieces = []
        queue = []
        midUtterance = false
        recognizing?.cancel()
        recognizing = nil
        observable.observeSamples { [weak lent] chunk, level in lent?.deliver(chunk, level) }
        // `giveBack()` drops this closure, which breaks the cycle through `lent`.
        lent.onReturn = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.loanEnded(lent) } }
        }
        return lent
    }

    private func loanEnded(_ ended: MicLoan) {
        guard loan === ended else { return }
        loan = nil
        (mic as? SampleObservable)?.observeSamples(nil)
        droppingTail = midUtterance
        midUtterance = false
        reconcile()
    }

    /// Applies what was asked for while the microphone was lent.
    private func reconcile() {
        if let message = failedWhileLent {
            failedWhileLent = nil
            if enabled { return fail(message) }
        }
        if !enabled { return close(to: .off) }
        if conversationWhileLent {
            conversationWhileLent = false
            return conversationStarted()
        }
        checkQuiet()
    }

    /// A spoken conversation started, by the phrase or by the shortcut. It uses its own microphone, so this one closes.
    package func conversationStarted() {
        guard enabled else { return }
        if loan != nil { conversationWhileLent = true; return }
        quietWatch?.cancel()
        quietWatch = nil
        closeMic()
        status = .inConversation
    }

    /// The conversation ended, or never got going. Listens for the phrase again.
    package func conversationEnded() {
        guard enabled, status == .inConversation else { return }
        open()
    }

    /// Opens the microphone again after a failure the user may have fixed, such as allowing the microphone.
    package func retry() {
        guard enabled else { return }
        if case .unavailable = status { open() }
    }

    /// The on-device speech model finished downloading or loading. Starts listening if it was waiting for the model, so the user
    /// does not have to restart. Does nothing in any other state.
    package func speechModelReady() {
        retry()
    }

    // MARK: Microphone

    private func open() {
        guard enabled, !starting else { return }
        if conversationActive() { return conversationStarted() }
        if let reason = unavailableReason() { return fail(reason) }
        if let reason = quietReason() { return pause(reason) }
        starting = true
        status = .starting
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            let allowed = await microphoneAllowed()
            guard enabled, current == generation, status == .starting else { return }
            guard allowed else {
                starting = false
                return fail("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone.")
            }
            let opened = makeMic()
            opened.onEvent = { [weak self] event in self?.micEvent(event) }
            // Stored before `start()` so `closeMic()` while opening cancels it at once instead of waiting for `start()` to return.
            mic = opened
            do {
                try await opened.start()
            } catch {
                guard enabled, current == generation, status == .starting else {
                    opened.stop()
                    return
                }
                starting = false
                return fail("Could not open the microphone: \(error.localizedDescription)")
            }
            guard enabled, current == generation, status == .starting else {
                opened.stop()
                return
            }
            starting = false
            status = .waiting
            watchQuiet()
        }
    }

    private func pause(_ reason: String) {
        closeMic()
        status = .paused(reason)
        watchQuiet()
    }

    private func fail(_ message: String) {
        closeMic()
        status = .unavailable(message)
    }

    private func close(to new: Status) {
        closeMic()
        quietWatch?.cancel()
        quietWatch = nil
        status = new
    }

    private func closeMic() {
        generation += 1
        mic?.stop()
        mic = nil
        pieces = []
        queue = []
        recognizing?.cancel()
        recognizing = nil
        starting = false
    }

    /// Checks for a call or a locked screen, closing the microphone when one starts and opening it when it is over.
    private func watchQuiet() {
        quietWatch?.cancel()
        let interval = quietCheckInterval
        quietWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled, enabled else { return }
                checkQuiet()
            }
        }
    }

    /// One tick of the quiet check, for a caller that is about to open a microphone and cannot wait for the next tick. Closes the
    /// microphone when `quietReason` says so, and the running check opens it again when the reason is gone.
    package func checkQuietNow() {
        guard enabled else { return }
        checkQuiet()
    }

    private func checkQuiet() {
        guard loan == nil else { return }
        switch (status, quietReason()) {
        case (.starting, let reason?), (.waiting, let reason?): pause(reason)
        case (.paused, nil): open()
        case (.paused(let old), let reason?) where reason != old: status = .paused(reason)
        default: break
        }
    }

    // MARK: Hearing

    private func micEvent(_ event: ConversationMicEvent) {
        guard status == .waiting else { return }
        if loan != nil {
            switch event {
            case .speechStarted: midUtterance = true
            case .utterance, .discarded: midUtterance = false
            case .failed(let message):
                failedWhileLent = message
                loan?.fail(message)
            case .piece: break
            }
            return
        }
        if droppingTail {
            switch event {
            case .utterance, .discarded:
                droppingTail = false
                return
            case .speechStarted, .piece:
                return
            case .failed:
                droppingTail = false
            }
        }
        switch event {
        case .speechStarted:
            pieces = []
        case .piece(let wav):
            pieces.append(wav)
        case .utterance(let wav):
            let all = Self.newest(pieces + [wav], within: speechLimits.upperBound)
            pieces = []
            recognize(Self.joined(all))
        case .discarded:
            pieces = []
        case .failed(let message):
            fail(message)
        }
    }

    private func recognize(_ wav: Data) {
        guard let seconds = WAV.duration(of: wav) else { return }
        guard speechLimits.contains(seconds) else {
            if seconds > speechLimits.upperBound {
                let levels = Self.decibels(of: wav)
                onDroppedForLength(seconds, levels.peak, levels.average)
            }
            return
        }
        // Two waiting at most: the newest ones matter, and a busy model must not pile up audio in memory.
        queue.append(wav)
        if queue.count > 2 { queue.removeFirst() }
        guard recognizing == nil else { return }
        let current = generation
        recognizing = Task { [weak self] in
            while let self, current == generation, !queue.isEmpty {
                let next = queue.removeFirst()
                do {
                    let text = try await transcribe(next)
                    guard current == generation, status == .waiting, loan == nil else { return }
                    if heard(text) { return }
                } catch is CancellationError {
                    return
                } catch {
                    guard current == generation else { return }
                    return fail(Self.message(for: error))
                }
            }
            guard let self, current == generation else { return }
            recognizing = nil
        }
    }

    /// Wakes the pet when `text` opens with the phrase. Returns whether it did.
    private func heard(_ text: String) -> Bool {
        let match = WakePhrase.detect(text, petName: petName(), desktopName: desktopName())
        lastHeard = text
        onHeard(text, match != nil)
        guard let match else { return false }
        // A call may have started since the last check. Nothing wakes then, and the next check closes the microphone.
        guard quietReason() == nil else { return false }
        quietWatch?.cancel()
        quietWatch = nil
        closeMic()
        status = .inConversation
        onWake(match.target, match.rest)
        return true
    }

    private static func message(for error: Error) -> String {
        if let known = error as? OnDeviceSpeechError { return known.errorDescription ?? "On-device speech is not ready." }
        return "Listening for the wake phrase failed: \(error.localizedDescription)"
    }

    /// The last parts that fit in `limit` seconds. Talking in the room before the phrase can fill an utterance past the limit, and
    /// the phrase is at the end of it. Parts end at quiet moments, so what is kept starts between words.
    nonisolated static func newest(_ parts: [Data], within limit: TimeInterval) -> [Data] {
        var kept: [Data] = []
        var total: TimeInterval = 0
        for part in parts.reversed() {
            let seconds = WAV.duration(of: part) ?? 0
            if !kept.isEmpty, total + seconds > limit { break }
            kept.insert(part, at: 0)
            total += seconds
        }
        return kept
    }

    /// Peak and RMS of a WAV in dB relative to full scale, -100 for silence.
    nonisolated static func decibels(of wav: Data) -> (peak: Double, average: Double) {
        let samples = WAV.samples(of: wav)
        guard !samples.isEmpty else { return (-100, -100) }
        func db(_ value: Double) -> Double { value <= 0 ? -100 : max(-100, 20 * log10(value / 32768)) }
        let peak = samples.map { abs(Double($0)) }.max() ?? 0
        let mean = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return (db(peak), db(mean.squareRoot()))
    }

    /// One WAV from the pieces of a long utterance and the rest that ended it.
    nonisolated static func joined(_ parts: [Data]) -> Data {
        guard parts.count > 1 else { return parts.first ?? WAV.encode([]) }
        return WAV.encode(parts.flatMap { WAV.samples(of: $0) })
    }
}

extension WakeWordListener.Status {
    /// One line for Settings, or nil when there is nothing to say.
    /// `petName` and `desktopName` are the phrases that are on, nil for one that is off.
    package func summary(petName: String?, desktopName: String? = nil) -> String? {
        let phrases = [petName, desktopName].compactMap { $0 }.filter { !$0.isEmpty }.map { "\"Hey \($0)\"" }
        let named = phrases.joined(separator: " or ")
        switch self {
        case .off: return nil
        case .starting: return "Opening microphone…"
        case .waiting: return "Listening for \(named)."
        case .paused(let reason): return "Paused during \(reason). It listens again when that is over."
        case .inConversation: return "In a conversation. It listens for \(named) again when that ends."
        case .unavailable(let message): return message
        }
    }

    package var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}
