import Foundation
import IronPetKit

/// Records spoken messages for the primary chat as a conversation. The voice shortcut starts listening. Utterances the
/// microphone cuts at short pauses are collected into one message, which ends after `endPauseSeconds` without speech or on a
/// second press of the shortcut. The utterances are transcribed, joined and handed to `onMessage`, which sends them to the
/// chat like typed text. The microphone stays open while the reply is written and read aloud, with echo cancellation on, so
/// the user can talk over the pet: any sound pauses the reading, and it continues when the sound turns out to hold no real word
/// (`VoiceGate`, which only reads a transcript that holds a real word, `TranscriptCleanup.hasWords`). A request stops the reading,
/// drops the rest of the reply, and what the user says is the next message. A message with no real word, or one the gate calls
/// noise, is not sent. The conversation goes on until Esc, the pill's button, a failed turn, or a call ends it. Silence never ends it.
@MainActor
package final class SpokenMessageRecorder: ObservableObject {
    package enum State: String { case idle, opening, listening, transcribing, waiting }

    @Published package private(set) var state: State = .idle
    /// The last transcribed message, for the pill.
    @Published package private(set) var heard: String?
    /// When the conversation began, for the elapsed time in the chat. Set once per conversation, not per message, and nil when it ends.
    @Published package private(set) var startedAt: Date?

    /// After something was said, the pause that ends the message. `Config.voiceMode.endPauseSeconds` in the app.
    package var endPauseSeconds: () -> TimeInterval = { ConfigStore.shared.config.voiceMode.endPauseSeconds }
    /// Waits out the end pause. Tests replace it so listening does not depend on the wall clock.
    package var silenceSleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// Why the pet must not listen right now ("a call", "a meeting recording"), or nil.
    package var quietReason: () -> String? = { nil }
    /// Whether the pet is reading a reply aloud.
    package var isSpeaking: () -> Bool = { false }
    /// Stops the reading and drops every sentence still queued, so the user's words cut in. The Mac one is `SpeechPlayer.stop()`.
    package var stopSpeech: () -> Void = {}
    /// Holds the reading while a sound is checked for words. The Mac one is `SpeechPlayer.pause()`.
    package var pauseSpeech: () -> Void = {}
    /// Continues a held reading. The Mac one is `SpeechPlayer.resume()`.
    package var resumeSpeech: () -> Void = {}
    /// The on-device classifier that tells a request from noise. Without a model, any real word counts as a request.
    package var voiceGate = VoiceGate()
    /// The app's own spoken line, so it is never heard as the user.
    package var echo: DesktopEchoGuard = .shared
    /// Called with every decision of the gate: a held reply that stopped or went on, a message that was sent or dropped. A clip that
    /// a newer one replaced reports nothing.
    package var onGateDecision: (VoiceGateDecision) -> Void = { _ in }
    package var now: () -> Date = { Date() }
    /// Whether the microphone may be used. The Mac one asks the system.
    package var microphoneAllowed: () async -> Bool = { false }
    package var makeMic: () -> ConversationListening = { UnsupportedConversationMic() }
    /// Called right before `makeMic`, every time the microphone is about to open. The wake phrase closes its own microphone here, so
    /// a Bluetooth headset is not asked to open two.
    package var willOpenMic: () -> Void = {}
    /// The voice server's key. The app passes the Keychain one.
    package var voiceKey = VoiceKey.unsupported
    package lazy var transcribe: (Data) async throws -> String = { [weak self] wav in
        let voice = ConfigStore.shared.config.voice
        let prompt = await MainActor.run { VoiceVocabulary.shared.prompt() }
        let text = try await Transcriber.configured(voice, apiKey: self?.voiceKey.load(), timeout: 30,
                                                    usageFeature: .voiceTranscription, prompt: prompt).transcribe(wav: wav)
        return text.isEmpty ? text : await VoiceVocabulary.shared.correct(text)
    }
    /// The recording ends with the first message instead of listening again for the next. The desktop agent's shortcut and its
    /// yes or no questions record one thing each.
    package var endsAfterMessage = false
    /// The transcribed message, to send to the chat.
    package var onMessage: (String) -> Void = { _ in }
    package var onStarted: () -> Void = {}
    package var onEnded: () -> Void = {}
    /// Something went wrong that the user should see in a bubble.
    package var onFailure: (String) -> Void = { _ in }
    package var quietCheckInterval: TimeInterval = 2
    /// When set, a conversation ends after this long listening with nothing said, and `onIdle` runs. The wake phrase sets it from
    /// `voiceMode.silenceSeconds`, because nobody is there to press Esc. The shortcut leaves it nil: that conversation goes on until
    /// the user ends it. It does not count while a message is being answered, since the reply can take minutes.
    package var idleLimit: TimeInterval?
    /// Waits out `idleLimit`. Tests replace it, as with `silenceSleep`.
    package var idleSleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// The conversation ended because `idleLimit` passed. `onEnded` follows.
    package var onIdle: () -> Void = {}
    /// `start` gave up before listening began: the microphone was refused or would not open, or a call is on. `onFailure` has
    /// said why. `onEnded` does not run, because `onStarted` did not.
    package var onStartFailed: () -> Void = {}

    package private(set) var mic: ConversationListening?
    private var work: Task<Void, Never>?
    private var endPause: Task<Void, Never>?
    /// The utterances of the message so far, in order. Each one is transcribed as its pieces arrive, so the end pause
    /// starts with most of the message already done.
    private var utterances: [StreamedClip] = []
    /// The utterance still being spoken: it is the last of `utterances`.
    private var openClip: StreamedClip?
    /// A second press cut the utterance in progress: the message is sent as soon as it arrives.
    private var sendOnUtterance = false
    private var quietWatch: Task<Void, Never>?
    private var idleWatch: Task<Void, Never>?
    /// Bumped by every end, so a transcription that was overtaken drops its result.
    private var generation = 0
    private var starting = false
    private var endRequested = false
    /// A message was sent and the chat has not yet said its turn is over. Listening goes on meanwhile, so what the user says next
    /// reaches the chat while the turn runs and is queued there like typed text.
    private var turnPending = false
    private var userSpeaking = false
    /// The reply is paused until the sound heard is known to hold a word or not.
    private var holding = false
    /// Bumped whenever a hold ends, so a transcription of an older hold does not touch the reply.
    private var holdToken = 0
    /// Clips of the current hold whose transcript is still awaited.
    private var pendingChecks = 0
    /// How often the current reply paused itself for a sound with no words, capped by `DesktopVoiceCut.selfPauseLimit`.
    private var replyPauses = 0
    private var wasSpeaking = false
    private let idleLevels = LevelBuffer()

    package init() {}

    package var isActive: Bool { state != .idle || starting }
    package var levels: LevelBuffer { mic?.levels ?? idleLevels }

    package var mood: PetMood? {
        switch state {
        case .idle: return nil
        case .listening: return .attentive
        case .opening, .transcribing, .waiting: return .working
        }
    }

    /// The voice shortcut: starts listening, or sends what has been said so far. With nothing said yet it ends listening.
    package func press() {
        switch state {
        case .idle:
            start()
        case .opening:
            cancel()
        case .listening:
            if userSpeaking {
                sendOnUtterance = true
                mic?.cutNow()
            } else if utterances.isEmpty {
                cancel()
            } else {
                send()
            }
        case .transcribing:
            break
        case .waiting:
            // The shortcut cuts the reply short and listens at once.
            resume()
        }
    }

    package func start() {
        guard !isActive else { return }
        if let reason = quietReason() {
            onFailure("Voice doesn't listen during \(reason).")
            return startFailed()
        }
        starting = true
        endRequested = false
        heard = nil
        startedAt = nil
        state = .opening
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            guard await microphoneAllowed() else {
                guard current == generation, !endRequested else { return }
                state = .idle
                onFailure("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.")
                return startFailed()
            }
            guard current == generation, !endRequested else { return }
            guard let opened = await openMic(generation: current) else {
                guard current == generation, !endRequested else { return }
                state = .idle
                return startFailed()
            }
            guard current == generation, !endRequested else {
                opened.stop()
                return
            }
            starting = false
            mic = opened
            startedAt = now()
            beginListening()
            watchQuiet()
            onStarted()
        }
    }

    /// Starts a conversation whose first message is already known: what the user said after the wake phrase. The message goes to
    /// `onMessage` at once, and the microphone opens when the reply is done, as after any message.
    package func start(withMessage text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return start() }
        guard !isActive else { return }
        if let reason = quietReason() {
            onFailure("Voice doesn't listen during \(reason).")
            return startFailed()
        }
        endRequested = false
        heard = message
        startedAt = now()
        state = .waiting
        turnPending = true
        watchQuiet()
        onStarted()
        onMessage(message)
        if state == .waiting, turnPending, !isSpeaking() { resume() }
    }

    /// `onStartFailed`, and the idle limit of the attempt is dropped so a later conversation from the shortcut does not inherit it.
    private func startFailed() {
        // Cleared before `onStartFailed`, so the listener that reacts to it does not see a conversation still starting.
        starting = false
        idleLimit = nil
        onStartFailed()
    }

    /// Opens the microphone off the main thread, or reports why it could not.
    private func openMic(generation current: Int) async -> ConversationListening? {
        willOpenMic()
        let opened = makeMic()
        opened.playback = isSpeaking()
        opened.onEvent = { [weak self] event in self?.micEvent(event) }
        // Stored before `start()` so `cancel()` while opening stops it at once instead of waiting for `start()` to return.
        mic = opened
        do {
            try await opened.start()
        } catch {
            if current == generation {
                mic = nil
                onFailure("Could not open the microphone: \(error.localizedDescription)")
            } else {
                opened.stop()
            }
            return nil
        }
        guard current == generation else {
            opened.stop()
            return nil
        }
        return opened
    }

    private func beginListening() {
        userSpeaking = false
        dropClips()
        sendOnUtterance = false
        state = .listening
        armIdle()
    }

    /// The reply to the last message is done, written and read. Listens again, or ends the conversation when the turn failed.
    /// The microphone opens even while the pet reads, so the user can cut in.
    package func turnEnded(failed: Bool) {
        turnPending = false
        switch state {
        case .waiting:
            if failed { return finish() }
            resume()
        case .listening:
            // Already listening for the next message, or hearing one: only a failure ends voice mode.
            if failed { finish() }
            else if let reason = quietReason() {
                onFailure("Stopped listening: \(reason) started.")
                finish()
            } else if !userSpeaking, utterances.isEmpty {
                armIdle()
            }
        case .opening:
            if failed { finish() }
        case .idle, .transcribing:
            break
        }
    }

    /// The pet started or stopped reading aloud. The microphone raises its bar for speech while the pet reads. If the user is
    /// already talking when the pet starts, the reading pauses until the sound is known to hold a word or not.
    package func speechEnded() {
        let speaking = isSpeaking()
        let newReply = speaking && !wasSpeaking
        wasSpeaking = speaking
        if newReply { replyPauses = 0 }
        if state == .opening {
            mic?.playback = speaking
            return
        }
        guard state == .listening else { return }
        if speaking, userSpeaking { return holdSpeech() }
        mic?.playback = speaking
        // The idle limit counts quiet time, not the time the pet spends reading.
        if speaking { idleWatch?.cancel() } else { armIdle() }
    }

    /// Pauses the reading for the sound being heard, unless this reply already paused itself `selfPauseLimit` times for nothing.
    private func holdSpeech() {
        guard VoiceBargeIn.mayHold(pauses: replyPauses, holding: holding) else { return }
        replyPauses += 1
        holding = true
        pendingChecks = 0
        pauseSpeech()
    }

    /// Ends the hold. `resume` lets the reading go on. A stop or a finished conversation passes false or true as fits.
    private func releaseHold(resume: Bool) {
        guard holding else { return }
        holding = false
        holdToken += 1
        pendingChecks = 0
        if resume { resumeSpeech() }
    }

    /// The sound held the reading and had no word: the reading goes on and listening as before.
    private func resumeAfterNoise() {
        releaseHold(resume: true)
        mic?.playback = isSpeaking()
        let sendNow = sendOnUtterance
        sendOnUtterance = false
        if !utterances.isEmpty {
            if sendNow { send() } else if !userSpeaking { armEndPause() }
        } else if !userSpeaking {
            armIdle()
        }
    }

    /// Waits for what a clip said while the reading is held. A real word stops the reading, anything else lets it go on.
    private func checkHeld(_ clip: StreamedClip) {
        pendingChecks += 1
        let token = holdToken
        let current = generation
        Task { [weak self] in
            let text = try? await clip.text()
            let stops: Bool
            var verdict: VoiceGateVerdict?
            var dropReason: AgentSpeechScreen.Reason?
            if let self, let text {
                if case .drop(let reason) = screen(text, from: clip.began) {
                    dropReason = reason
                    stops = false
                } else {
                    verdict = await AgentSpeechScreen.verdict(of: voiceGate, text)
                    stops = VoiceBargeIn.gatedStops(verdictStopsReply: verdict?.stopsReply ?? false)
                }
            } else { stops = false }
            guard let self, current == generation, token == holdToken, holding, state == .listening else { return }
            pendingChecks -= 1
            if let text, let dropReason {
                onGateDecision(VoiceGateDecision(at: now(), source: .voiceMode, text: text, verdict: nil, outcome: .replyResumed, reason: dropReason.rawValue))
            } else if let text, let verdict {
                onGateDecision(VoiceGateDecision(at: now(), source: .voiceMode, text: text, verdict: verdict, outcome: stops ? .replyStopped : .replyResumed))
            }
            if stops {
                releaseHold(resume: false)
                stopSpeech()
                mic?.playback = false
                if sendOnUtterance { send() } else if !userSpeaking { armEndPause() }
            } else {
                clip.cancel()
                utterances.removeAll { $0 === clip }
                if pendingChecks == 0, !userSpeaking { resumeAfterNoise() }
            }
        }
    }

    private func resume() {
        guard state == .waiting else { return }
        if let reason = quietReason() {
            onFailure("Stopped listening: \(reason) started.")
            return finish()
        }
        state = .opening
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            guard let opened = await openMic(generation: current) else {
                if current == generation, state == .opening { finish() }
                return
            }
            guard current == generation, state == .opening else {
                opened.stop()
                return
            }
            mic = opened
            beginListening()
        }
    }

    /// Stops listening or transcribing and drops the message.
    package func cancel() {
        if starting {
            endRequested = true
            generation += 1
            mic?.stop()
            mic = nil
            state = .idle
            return startFailed()
        }
        guard state != .idle else { return }
        generation += 1
        releaseHold(resume: true)
        work?.cancel()
        work = nil
        finish()
    }

    /// `--test-mode`: an utterance as if the microphone had just cut it.
    package func hear(_ audio: Data) {
        micEvent(.speechStarted)
        micEvent(.utterance(audio))
    }

    /// Shows a state for preview renders. Nothing listens or runs.
    package func loadPreview(state: State, heard: String? = nil) {
        self.state = state
        self.heard = heard
        startedAt = now().addingTimeInterval(-12)
        for index in 0..<120 {
            idleLevels.record(index % 40 > 24 ? Float(0.25 + 0.5 * abs(sin(Double(index)))) : 0.04)
            idleLevels.tick()
        }
    }

    private func finish() {
        generation += 1
        releaseHold(resume: true)
        endPause?.cancel()
        idleWatch?.cancel()
        idleLimit = nil
        quietWatch?.cancel()
        mic?.stop()
        mic = nil
        userSpeaking = false
        dropClips()
        sendOnUtterance = false
        turnPending = false
        startedAt = nil
        state = .idle
        onEnded()
    }

    private func micEvent(_ event: ConversationMicEvent) {
        guard state == .listening else { return }
        switch event {
        case .speechStarted:
            // The microphone only reports speech over the pet's voice when it is loud and long enough to be the user.
            if isSpeaking() { holdSpeech() }
            mic?.playback = false
            userSpeaking = true
            endPause?.cancel()
            idleWatch?.cancel()
            _ = currentClip()
        case .piece(let wav):
            currentClip().add(wav)
        case .utterance(let wav):
            userSpeaking = false
            // After a piece cut at the very end the rest can be empty: nothing to send to the server.
            if wav != WAV.encode([]) { currentClip().add(wav) }
            let clip = openClip
            openClip = nil
            if holding, let clip { return checkHeld(clip) }
            if sendOnUtterance { send() } else { armEndPause() }
        case .discarded:
            userSpeaking = false
            if let clip = openClip {
                clip.cancel()
                utterances.removeAll { $0 === clip }
                openClip = nil
            }
            if holding {
                if pendingChecks == 0 { resumeAfterNoise() }
                return
            }
            let sendNow = sendOnUtterance
            sendOnUtterance = false
            if !utterances.isEmpty { if sendNow { send() } else { armEndPause() } } else { armIdle() }
        case .failed(let message):
            onFailure(message)
            cancel()
        }
    }

    /// The clip the next piece belongs to, started when the user starts talking.
    private func currentClip() -> StreamedClip {
        if let openClip { return openClip }
        let clip = StreamedClip(began: now()) { [weak self] wav in
            guard let self else { throw CancellationError() }
            return try await self.transcribe(wav)
        }
        utterances.append(clip)
        openClip = clip
        return clip
    }

    /// The shared screen over what a clip heard, from when its audio began (with the echo lag) to now.
    /// A sentence with no word is left to the voice gate, which logs it with its own verdict.
    private func screen(_ text: String, from began: Date) -> AgentSpeechScreen.Outcome {
        let outcome = AgentSpeechScreen(echo: echo).screen(text, from: began.addingTimeInterval(-DesktopEchoGuard.lag), to: now(), path: "voice mode")
        return outcome == .drop(.noWords) ? .keep : outcome
    }

    private func dropClips() {
        for clip in utterances { clip.cancel() }
        utterances = []
        openClip = nil
    }

    private func send() {
        endPause?.cancel()
        idleWatch?.cancel()
        let clips = utterances
        utterances = []
        openClip = nil
        sendOnUtterance = false
        // A hold still open is decided by the whole message below.
        let wasHolding = holding
        releaseHold(resume: false)
        // The microphone closes now: the message is complete, and nothing more is heard while it is transcribed.
        mic?.stop()
        mic = nil
        state = .transcribing
        let current = generation
        work = Task { [weak self] in
            guard let self else { return }
            var parts: [String] = []
            do {
                for clip in clips {
                    let part = try await clip.text().trimmingCharacters(in: .whitespacesAndNewlines)
                    if !part.isEmpty { parts.append(part) }
                }
            } catch is CancellationError {
                clips.forEach { $0.cancel() }
                if wasHolding { resumeSpeech() }
                return
            } catch {
                clips.forEach { $0.cancel() }
                guard current == generation else { return }
                if wasHolding { resumeSpeech() }
                onFailure("Could not transcribe what you said: \(error.localizedDescription)")
                return finish()
            }
            guard current == generation else { return }
            work = nil
            let text = parts.joined(separator: " ")
            // A held reply stops for a request and goes on otherwise. Without a held reply, only clear noise is dropped.
            let sent: Bool
            let dropReason: AgentSpeechScreen.Reason?
            if case .drop(let reason) = screen(text, from: clips.first?.began ?? now()) { dropReason = reason } else { dropReason = nil }
            let verdict = dropReason == nil ? await AgentSpeechScreen.verdict(of: voiceGate, text) : VoiceGateVerdict(basis: .noWords)
            if dropReason != nil { sent = false } else if wasHolding { sent = verdict.stopsReply } else { sent = verdict.sends }
            guard current == generation else {
                if wasHolding { resumeSpeech() }
                return
            }
            let outcome: VoiceGateDecision.Outcome = wasHolding ? (sent ? .replyStopped : .replyResumed) : (sent ? .sent : .dropped)
            if let dropReason {
                onGateDecision(VoiceGateDecision(at: now(), source: .voiceMode, text: text, verdict: nil, outcome: wasHolding ? .replyResumed : .dropped, reason: dropReason.rawValue))
            } else {
                onGateDecision(VoiceGateDecision(at: now(), source: .voiceMode, text: text, verdict: verdict, outcome: outcome))
            }
            if wasHolding { if sent { stopSpeech() } else { resumeSpeech() } }
            // The reply used its pauses before this speech began, so no hold was open: a request still stops the reading.
            else if sent, verdict.stopsReply, isSpeaking() { stopSpeech() }
            guard sent else {
                // Noise, a cough or a filler: nothing to send and nothing to say. Listening goes on.
                if endsAfterMessage {
                    onFailure("I didn't catch that.")
                    return finish()
                }
                state = .waiting
                return resume()
            }
            heard = text
            state = .waiting
            turnPending = true
            onMessage(text)
            if endsAfterMessage { return finish() }
            // The turn may run for a while. Listening goes on, also while the pet reads, so the next sentence is queued.
            if state == .waiting, turnPending { resume() }
        }
    }

    /// Ends the conversation when `idleLimit` passes with nothing said. Not while a message is being answered, and not once the
    /// user has started a message: the end pause takes over then.
    private func armIdle() {
        idleWatch?.cancel()
        guard let limit = idleLimit, !turnPending, !userSpeaking, !isSpeaking(), utterances.isEmpty else { return }
        let sleep = idleSleep
        idleWatch = Task { [weak self] in
            try? await sleep(limit)
            guard let self, !Task.isCancelled, state == .listening, !userSpeaking, utterances.isEmpty, !turnPending else { return }
            onIdle()
            cancel()
        }
    }

    private func armEndPause() {
        endPause?.cancel()
        let seconds = endPauseSeconds()
        let sleep = silenceSleep
        endPause = Task { [weak self] in
            try? await sleep(seconds)
            guard let self, !Task.isCancelled, state == .listening, !userSpeaking, !utterances.isEmpty else { return }
            send()
        }
    }

    /// Stops listening when a call or a meeting recording starts.
    private func watchQuiet() {
        quietWatch?.cancel()
        let interval = quietCheckInterval
        quietWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled, state != .idle else { return }
                if let reason = quietReason() {
                    onFailure("Stopped listening: \(reason) started.")
                    return cancel()
                }
            }
        }
    }
}
