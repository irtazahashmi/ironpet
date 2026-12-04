import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit

/// How the on-device models are doing, as the ready screen needs to say it.
package enum OnDeviceVoiceStatus: Equatable {
    case downloading(fraction: Double)
    case ready
    case failed
}

/// The plain rules of the onboarding Voice step: the answer line it records and what the ready screen adds to it.
package enum OnboardingVoice {
    /// The answer for "On this Mac". The ready screen appends the live download state to it.
    package static let onDeviceAnswer = "On this Mac"
    private static let apiAnswerPrefix = "Speech API"

    package static func apiAnswer(baseURL: URL) -> String {
        "\(apiAnswerPrefix) · \(baseURL.host ?? baseURL.absoluteString)"
    }

    package static func isAPIAnswer(_ answer: String?) -> Bool { answer?.hasPrefix(apiAnswerPrefix) == true }

    /// The line on the ready screen. The download goes on after the user continues, so the stored answer is not enough.
    package static func readyDetail(answer: String, status: OnDeviceVoiceStatus?) -> String {
        guard answer == onDeviceAnswer, let status else { return answer }
        switch status {
        case .ready: return "\(answer) · ready"
        case .failed: return "\(answer) · download failed, retry in Settings"
        case .downloading(let fraction): return "\(answer) · downloading \(Int((min(1, max(0, fraction)) * 100).rounded()))%"
        }
    }

    /// The model and voice names a known API expects. The config defaults are mlx-audio names, which api.openai.com rejects, and
    /// the step asks only for a URL and a key. Nil for any other host: its models are whatever Settings already holds.
    package struct APIModels: Equatable {
        package let transcription: String
        package let speech: String
        package let voice: String
    }

    package static func models(for url: URL) -> APIModels? {
        url.host?.lowercased() == "api.openai.com" ? APIModels(transcription: "whisper-1", speech: "tts-1", voice: "alloy") : nil
    }

    /// An http(s) URL with a host, or nil. Trims spaces and a trailing slash, as the server settings do.
    package static func parseBaseURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// Asks a speech API whether the base URL and key work, by sending one second of a quiet tone for transcription. That proves the
/// address, the key and the model are accepted without needing speech.
package struct VoiceAPICheck {
    package init(session: URLSession = .shared, timeout: TimeInterval = 20) {
        self.session = session
        self.timeout = timeout
    }

    private let session: URLSession
    private let timeout: TimeInterval

    package static let testClip: Data = {
        let samples = (0..<WAV.sampleRate).map { Int16(sin(Double($0) * 2 * .pi * 440 / Double(WAV.sampleRate)) * 3000) }
        return WAV.encode(samples)
    }()

    /// Nil when the API accepted the clip, else the message to show in the card.
    package func run(baseURL: String, model: String, apiKey: String?) async -> String? {
        guard let url = OnboardingVoice.parseBaseURL(baseURL) else {
            return "That is not a web address. Use one that starts with https:// or http://."
        }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriber = Transcriber(baseURL: url.absoluteString, model: model, apiKey: key?.isEmpty == false ? key : nil,
                                      session: session, timeout: timeout)
        do {
            _ = try await transcriber.transcribe(wav: Self.testClip)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
