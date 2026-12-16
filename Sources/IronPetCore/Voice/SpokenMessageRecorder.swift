import Foundation
import IronPetKit

/// Records spoken messages for the primary chat as a conversation. The voice shortcut starts listening. Utterances the
/// microphone cuts at short pauses are collected into one message, which ends after `endPauseSeconds` without speech or on a
/// second press of the shortcut. The utterances are transcribed, joined and handed to `onMessage`, which sends them to the
/// chat like typed text. The microphone stays open while the reply is written and read aloud, with echo cancellation on, so
/// the user can talk over the pet: the reading stops, the rest of the reply is dropped and what the user says is the next
/// message. The conversation goes on until Esc, the pill's button, a failed turn, or a call ends it. Silence never ends it.
@MainActor
package final class SpokenMessageRecorder: ObservableObject {
    package enum State: String { case idle, listening, transcribing, waiting }

    @Published package private(set) var state: State = .idle
    /// The last transcribed message, for the pill.
    @Published package private(set) var heard: String?

    /// After something was said, the pause that ends the message. `Config.voiceMode.endPauseSeconds` in the app.
    package var endPauseSeconds: () -> TimeInterval = { ConfigStore.shared.config.voiceMode.endPauseSeconds }
    /// Waits out the end pause. Tests replace it so listening does not depend on the wall clock.
    package var silenceSleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// Why the pet must not listen right now ("a call", "a meeting recording"), or nil.
    package var quietReason: () -> String? = { nil }
    /// Whether the pet is reading a reply aloud.
    package var isSpeaking: () -> Bool = { false }
    /// Stops the reading and drops every sentence still queued, so the user's speech cuts in. The Mac one is `SpeechPlayer.stop()`.
    package var stopSpeech: () -> Void = {}
    /// Whether the microphone may be used. The Mac one asks the system.
    package var microphoneAllowed: () async -> Bool = { false }
    package var makeMic: () -> ConversationListening = { UnsupportedConversationMic() }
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
    private let idleLevels = LevelBuffer()

    package init() {}

    package var isActive: Bool { state != .idle || starting }
    package var levels: LevelBuffer { mic?.levels ?? idleLevels }

    package var mood: PetMood? {
        switch state {
        case .idle: return nil
        case .listening: return .attentive
        case .transcribing, .waiting: return .working
        }
    }

    /// The voice shortcut: starts listening, or sends what has been said so far. With nothing said yet it ends listening.
    package func press() {
        switch state {
        case .idle:
            start()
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
        Task { [weak self] in
            guard let self else { return }
            defer { starting = false }
            guard await microphoneAllowed() else {
                onFailure("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.")
                return startFailed()
            }
            guard !endRequested else { return startFailed() }
            guard let opened = openMic() else { return startFailed() }
            guard !endRequested else {
                opened.stop()
                return startFailed()
            }
            mic = opened
            heard = nil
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

    /// Opens the microphone, or reports why it could not.
    private func openMic() -> ConversationListening? {
        let opened = makeMic()
        opened.playback = isSpeaking()
        opened.onEvent = { [weak self] event in self?.micEvent(event) }
        do {
            try opened.start()
        } catch {
            onFailure("Could not open the microphone: \(error.localizedDescription)")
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
        case .idle, .transcribing:
            break
        }
    }

    /// The pet started or stopped reading aloud. The microphone raises its bar for speech while the pet reads. If the user is
    /// already talking when the pet starts, the pet stops: the user has the floor.
    package func speechEnded() {
        guard state == .listening else { return }
        let speaking = isSpeaking()
        if speaking, userSpeaking { return stopSpeech() }
        mic?.playback = speaking
        // The idle limit counts quiet time, not the time the pet spends reading.
        if speaking { idleWatch?.cancel() } else { armIdle() }
    }

    private func resume() {
        guard state == .waiting else { return }
        if let reason = quietReason() {
            onFailure("Stopped listening: \(reason) started.")
            return finish()
        }
        guard let opened = openMic() else { return finish() }
        mic = opened
        beginListening()
    }

    /// Stops listening or transcribing and drops the message.
    package func cancel() {
        if starting { endRequested = true }
        guard state != .idle else { return }
        generation += 1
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
    }

    private func finish() {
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
        state = .idle
        onEnded()
    }

    private func micEvent(_ event: ConversationMicEvent) {
        guard state == .listening else { return }
        switch event {
        case .speechStarted:
            // The microphone only reports speech over the pet's voice when it is loud and long enough to be the user.
            if isSpeaking() { stopSpeech() }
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
            openClip = nil
            if sendOnUtterance { send() } else { armEndPause() }
        case .discarded:
            userSpeaking = false
            if let clip = openClip {
                clip.cancel()
                utterances.removeAll { $0 === clip }
                openClip = nil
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
        let clip = StreamedClip { [weak self] wav in
            guard let self else { throw CancellationError() }
            return try await self.transcribe(wav)
        }
        utterances.append(clip)
        openClip = clip
        return clip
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
                return
            } catch {
                clips.forEach { $0.cancel() }
                guard current == generation else { return }
                onFailure("Could not transcribe what you said: \(error.localizedDescription)")
                return finish()
            }
            guard current == generation else { return }
            work = nil
            let text = parts.joined(separator: " ")
            guard !text.isEmpty else {
                onFailure("I didn't catch that.")
                return finish()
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
