import AVFoundation
import Foundation

/// Plays one WAV clip. `AVAudioPlayer` in the app, a recording fake in tests.
@MainActor
protocol ClipEngine: AnyObject {
    /// Starts the clip after `leadIn` seconds and calls `onFinish` when it ends. A clip cut by `stop()`, also during the lead-in, does not
    /// call it.
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws
    func stop()
    /// Called when the output route changed or the session was activated again, so the next clip needs a lead-in.
    var onRouteChange: (@MainActor () -> Void)? { get set }
    /// Called when a clip that plays dies on its own: it cannot be decoded, or a call or another app interrupts it. `onFinish` is not
    /// called for that clip. The string says what happened and is shown to the user.
    var onFailure: (@MainActor (String) -> Void)? { get set }
}

@MainActor
final class AudioPlayerEngine: NSObject, ClipEngine, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var finished: (@MainActor () -> Void)?
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    private var interruption: NSObjectProtocol?
    private var routeChange: NSObjectProtocol?
    private var starting: Task<Void, Never>?

    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {
        let next = try AVAudioPlayer(data: wav)
        next.delegate = self
        // Loads the buffers now, so `play()` does not spend its first milliseconds on that.
        next.prepareToPlay()
        starting?.cancel()
        finished = onFinish
        player = next
        if routeChange == nil {
            routeChange = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onRouteChange?() }
            }
        }
        if interruption == nil {
            interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began else { return }
                // The system deactivates the session for an interruption, so the next clip reactivates it and needs the lead-in again.
                MainActor.assumeIsolated {
                    self?.onRouteChange?()
                    self?.died("Another app or a call interrupted the reply.")
                }
            }
        }
        // The session activates off the main thread (`setActive` on it is an "AVAudioSession Hang Risk"), so the clip starts after that
        // and after the lead-in. The output route needs a moment after the session activates or the route changes, and a clip that
        // starts at once loses its first word. Starting later costs the user that moment of silence instead.
        starting = Task { [weak self] in
            do {
                try await SystemMicSession.activateForPlayback()
            } catch {
                guard !Task.isCancelled, let self, player === next else { return }
                starting = nil
                player = nil
                finished = nil
                onFailure?(error.localizedDescription)
                return
            }
            if leadIn > 0 { try? await Task.sleep(nanoseconds: UInt64(leadIn * 1_000_000_000)) }
            guard !Task.isCancelled, let self, player === next else { return }
            starting = nil
            do {
                try start(next)
            } catch {
                // `start` already dropped the clip, so `died` would return early and the reply would hang.
                onFailure?(error.localizedDescription)
            }
        }
    }

    private func start(_ next: AVAudioPlayer) throws {
        guard next.play() else {
            player = nil
            finished = nil
            throw MicError.unavailable("the clip did not start")
        }
    }

    func stop() {
        // A clip cut during its lead-in never played, so the next clip is still the first one.
        if starting != nil { onRouteChange?() }
        starting?.cancel()
        starting = nil
        finished = nil
        player?.delegate = nil
        player?.stop()
        player = nil
    }

    /// The clip ended without finishing: drop it and tell the player why.
    private func died(_ reason: String) {
        guard player != nil else { return }
        // A clip that died during its lead-in never played, so the next clip is still the first one.
        if starting != nil { onRouteChange?() }
        starting?.cancel()
        starting = nil
        finished = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        onFailure?(reason)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.died("The reply audio could not be played: \(error?.localizedDescription ?? "decoding failed").") }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard flag else { return died("The reply audio stopped before its end.") }
            let done = finished
            finished = nil
            self.player = nil
            done?()
        }
    }
}

/// The clips of a spoken reply, played one after another as they arrive. A stopped reply stays stopped: clips of it that are still
/// on their way are dropped when they arrive.
@MainActor
final class ReplyPlayer {
    private let engine: any ClipEngine
    private var queue: [(reply: String, wav: Data)] = []
    private var playing: String?
    /// The reply the Mac is still sending.
    private var receiving: String?
    private var dropped: Set<String> = []
    /// Seconds of silence before the first clip after the session activated or the route changed. The value is a guess until measured
    /// on a phone and a Bluetooth headset.
    static let leadIn: TimeInterval = 0.25
    /// The next clip is the first since the session activated or the route changed.
    private var needsLeadIn = true

    /// Called after the state changed, so the screen can show it.
    var onChange: () -> Void = {}
    var onError: (String) -> Void = { _ in }

    init(engine: any ClipEngine) {
        self.engine = engine
        self.engine.onFailure = { [weak self] reason in self?.clipFailed(reason) }
        self.engine.onRouteChange = { [weak self] in self?.needsLeadIn = true }
    }

    /// The clip that plays died. The rest of its reply is dropped, so the button returns to Speak and the user sees why.
    private func clipFailed(_ reason: String) {
        guard let reply = playing else { return }
        onError(reason)
        dropped.insert(reply)
        receiving = receiving == reply ? nil : receiving
        queue.removeAll { $0.reply == reply }
        playing = nil
        playNext()
        onChange()
    }

    /// A clip plays, one waits, or the Mac is still sending the reply.
    var isBusy: Bool { playing != nil || !queue.isEmpty || receiving != nil }

    /// The reply that plays, or the next one in line, or the one the Mac is still sending. Nil when nothing is busy.
    var current: String? { playing ?? queue.first?.reply ?? receiving }

    /// The user asked the Mac to read `reply`, which may be one that was stopped before. Its clips are expected now.
    func begin(reply: String) {
        dropped.remove(reply)
        receiving = reply
        onChange()
    }

    /// The Mac announced a clip of `reply`.
    func receive(reply: String) {
        guard !dropped.contains(reply) else { return }
        receiving = reply
        onChange()
    }

    /// A clip of `reply` arrived. Clips of a reply that was stopped are ignored.
    func add(reply: String, wav: Data) {
        guard !dropped.contains(reply) else { return }
        queue.append((reply, wav))
        if playing == nil { playNext() }
        onChange()
    }

    /// The Mac has sent every clip of `reply`.
    func finish(reply: String) {
        if receiving == reply { receiving = nil }
        onChange()
    }

    /// Cuts the clip that plays and drops the queue and the rest of the reply. The model calls this before it tells the Mac to stop.
    func stop() {
        engine.stop()
        for reply in [playing, receiving].compactMap({ $0 }) + queue.map(\.reply) { dropped.insert(reply) }
        queue = []
        playing = nil
        receiving = nil
        onChange()
    }

    private func playNext() {
        guard !queue.isEmpty else {
            playing = nil
            return
        }
        let clip = queue.removeFirst()
        playing = clip.reply
        let leadIn = needsLeadIn ? Self.leadIn : 0
        needsLeadIn = false
        do {
            try engine.play(clip.wav, leadIn: leadIn) { [weak self] in
                guard let self else { return }
                playing = nil
                playNext()
                onChange()
            }
        } catch {
            onError(error.localizedDescription)
            dropped.insert(clip.reply)
            queue.removeAll { $0.reply == clip.reply }
            playing = nil
            playNext()
        }
    }
}
