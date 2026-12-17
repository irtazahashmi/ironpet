import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where the desktop agent's speech-to-text runs. Its own choice: changing it never changes voice mode or dictation, and changing
/// those never changes it. Not stored (nil) means as before: Parakeet on this Mac for live listening, and the Voice settings for the
/// recorder path when Parakeet is not loaded.
package struct DesktopSpeechChoice: Codable, Equatable {
    package var provider = VoiceProvider.onDevice
    /// The speech server for `.server`. The key is the one Voice has for the same server (`DesktopSpeechKey`).
    package var baseUrl = ""
    package var model = ""

    package init(provider: VoiceProvider = .onDevice, baseUrl: String = "", model: String = "") {
        self.provider = provider
        self.baseUrl = baseUrl
        self.model = model
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = (try? c.decodeIfPresent(VoiceProvider.self, forKey: .provider)) ?? provider
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? baseUrl
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? model
    }
}

/// The key lookup for the desktop agent's speech server, in one place. Until the shared key picker (#1002) lands it is the key Voice
/// holds for its server; #1002 swaps this one function.
package enum DesktopSpeechKey {
    /// The key picked for this feature, else the Voice key. One place, so a later change touches only this function.
    package static func load(picked: String?, voiceKey: VoiceKey) -> String? { picked ?? voiceKey.load() }
    package static func isSet(picked: String?, voiceKey: VoiceKey) -> Bool { picked != nil || voiceKey.isSet }
}

package enum DesktopSTT {
    package enum Engine: Equatable {
        case device
        case server(baseURL: String, model: String)
    }

    package static func engine(for control: Config.DesktopControl) -> Engine {
        guard let choice = control.speech, choice.provider == .server else { return .device }
        return .server(baseURL: choice.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines), model: choice.model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The engine when the desktop agent has no choice of its own: this Mac's model, except that a Mac without it follows the Voice
    /// settings when those name a speech server, so the mode works without the download.
    package static func engine(for control: Config.DesktopControl, voice: Config.Voice, localModelReady: Bool) -> Engine {
        if control.speech != nil { return engine(for: control) }
        let address = voice.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !localModelReady, voice.provider == .server, !address.isEmpty else { return .device }
        return .server(baseURL: address, model: voice.model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether "Act while I talk" can work, and the one line that says why not. It needs a decode every 150 ms, which only Parakeet on
    /// this Mac can do. With a speech server each sentence is sent once when it ends.
    package static func actWhileTalking(_ engine: Engine) -> (available: Bool, reason: String?) {
        switch engine {
        case .device: return (true, nil)
        case .server: return (false, "Needs speech on this Mac. With a speech server, each sentence is sent once you finish it, then the agent acts.")
        }
    }

    /// What the section says about the choice. With a server the speech leaves this Mac.
    package static func privacyNote(_ engine: Engine) -> String {
        switch engine {
        case .device: return "Your speech is transcribed on this Mac and never sent anywhere."
        case .server(let url, _): return "Your speech is sent to the server at \(url.isEmpty ? "the address below" : url). Only finished sentences are sent, never silence or background noise."
        }
    }

    package enum ParakeetState: Equatable { case missing, downloading, preparing, ready, failed(String) }

    /// What is wrong now, as one plain sentence for the section and the pill, or nil when listening can start.
    package static func problem(_ engine: Engine, parakeet: ParakeetState, hasKeyIfRequired: Bool = true) -> String? {
        switch engine {
        case .server(let url, _):
            if url.isEmpty { return "Set the speech server address in Settings, Desktop agent." }
            let parsed = URL(string: url)
            if parsed?.host == nil || !["http", "https"].contains(parsed?.scheme?.lowercased() ?? "") {
                return "The speech server address needs http:// or https:// at the start: \(url)"
            }
            return hasKeyIfRequired ? nil : "No API key for the speech server. Pick one under Settings, Desktop agent, Speech to text, or set the Voice key."
        case .device:
            switch parakeet {
            case .ready: return nil
            case .missing: return "The speech model is not downloaded. Download Parakeet in Settings, Desktop agent. Until then ironpet uses the slower recorder."
            case .downloading: return "The speech model is still downloading. Until then ironpet uses the slower recorder."
            case .preparing: return "Preparing\u{2026}"
            case .failed(let message): return "The speech model failed to download: \(message)"
            }
        }
    }

    /// The short line the pill shows when listening starts on the recorder because Parakeet is not ready. Nil when there is nothing to say.
    package static func pillNotice(_ engine: Engine, parakeet: ParakeetState) -> String? {
        guard case .device = engine else { return nil }
        switch parakeet {
        case .missing: return "Speech model not downloaded, using the slower recorder"
        case .downloading: return "Speech model still downloading, using the slower recorder"
        case .failed: return "Speech model failed to download, using the slower recorder"
        case .preparing, .ready: return nil
        }
    }

    /// A failed request to the speech server, with the plain cause for a connection problem.
    package static func serverFailure(_ error: Error) -> String {
        guard let url = error as? URLError else { return serverFailure(error.localizedDescription) }
        switch url.code {
        case .cannotFindHost, .dnsLookupFailed: return "Cannot find the speech server. Check the address under Settings, Desktop agent."
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
            return "Cannot connect to the speech server. Check the address and that it is running."
        case .timedOut: return "The speech server did not answer in time."
        case .unsupportedURL: return "The speech server address needs http:// or https:// at the start."
        default: return serverFailure(error.localizedDescription)
        }
    }

    /// A failed request to the speech server, as a pill message. There is no fallback to another engine.
    package static func serverFailure(_ description: String) -> String {
        "The speech server did not answer: \(description). Check the address and key under Settings, Desktop agent."
    }
}

/// Speech-to-text through a server, shaped like the live transcriber the listener already uses. It never decodes while the user talks:
/// it waits for the end of the sentence (silence measured here, on this Mac), then sends the sentence once. Silence and noise are never
/// sent. A failed request returns nothing and reports through `onError`; there is no other engine to fall back to.
package final class DesktopServerTranscriber: DesktopLiveTranscribing, @unchecked Sendable { // the mutable counters are touched only under `lock`.
    package typealias Send = @Sendable ([Float]) async throws -> String

    private let send: Send
    private let onError: @Sendable (String) -> Void
    private let sampleRate = 16_000.0
    private let silence: Double
    private let threshold: Float
    private let lock = NSLock()
    private var sentCount = 0
    private var cached = ""
    private var lastCount = 0

    package init(silence: Double = 0.7, threshold: Float = 0.02, send: @escaping Send, onError: @escaping @Sendable (String) -> Void) {
        self.silence = silence
        self.threshold = threshold
        self.send = send
        self.onError = onError
    }

    package func transcribe(_ samples: [Float]) async throws -> String {
        lock.lock()
        if samples.count < lastCount { sentCount = 0; cached = "" }
        lastCount = samples.count
        let sent = sentCount, held = cached
        lock.unlock()
        // New voiced audio since the last upload, enough to be speech and not a click or a hum.
        guard Self.voicedSeconds(samples[min(sent, samples.count)...], threshold: threshold, rate: sampleRate) >= 0.25 else { return held }
        guard Self.tailSilent(samples, seconds: silence, threshold: threshold, rate: sampleRate) else { return held }
        let text: String
        do { text = try await send(samples) } catch {
            onError(DesktopSTT.serverFailure(error))
            lock.lock(); sentCount = samples.count; lock.unlock()
            return held
        }
        lock.lock()
        sentCount = samples.count
        cached = text
        lock.unlock()
        return text
    }

    /// Seconds of 20 ms frames whose level is above `threshold`.
    static func voicedSeconds(_ samples: ArraySlice<Float>, threshold: Float, rate: Double) -> Double {
        let frame = Int(rate * 0.02)
        guard frame > 0, samples.count >= frame else { return 0 }
        var voiced = 0
        var index = samples.startIndex
        while index + frame <= samples.endIndex {
            var sum: Float = 0
            for value in samples[index..<index + frame] { sum += value * value }
            if (sum / Float(frame)).squareRoot() > threshold { voiced += 1 }
            index += frame
        }
        return Double(voiced) * 0.02
    }

    static func tailSilent(_ samples: [Float], seconds: Double, threshold: Float, rate: Double) -> Bool {
        let count = Int(seconds * rate)
        guard samples.count >= count else { return false }
        return voicedSeconds(samples[(samples.count - count)...], threshold: threshold, rate: rate) == 0
    }
}
