import Foundation
import IronPetCore
import IronPetKit

/// Speech on a Windows or Linux server: whisper.cpp transcribes and Supertonic-3 speaks, both inside `ironpet-speech`. The audio goes by
/// file, because the host and the helper share a computer, and nothing here opens a network connection.
package struct HelperSpeechEngine: OnDeviceSpeechEngine {
    private let helper: SpeechHelperTransport
    private let temporaryFolder: URL
    /// The person's word list, as whisper's initial prompt. Empty when there is none.
    private let prompt: @Sendable () -> String

    package init(helper: SpeechHelperTransport, temporaryFolder: URL = FileManager.default.temporaryDirectory, prompt: @escaping @Sendable () -> String = { "" }) {
        self.helper = helper
        self.temporaryFolder = temporaryFolder
        self.prompt = prompt
    }

    /// The helper's name for each speech to text model of this computer.
    package static func helperModel(_ model: SpeechModelID) -> String? {
        switch model {
        case .whisperSmall: "whisper-small"
        case .whisperTurbo: "whisper-turbo"
        default: nil
        }
    }

    /// The model to transcribe with. Small and Large are what they say. Parakeet and Whisper Large v3 are the Mac's, and a config that
    /// names one of them (the default is Parakeet) gets the Whisper model that is downloaded, Small first.
    package static func resolve(_ model: SpeechModelID, helper: SpeechHelperTransport) async -> String {
        if let name = helperModel(model) { return name }
        let status = try? await helper.request("status")
        let ready = (status?["models"] as? [[String: Any]] ?? []).filter { $0["state"] as? String == "ready" }.compactMap { $0["id"] as? String }
        return ["whisper-small", "whisper-turbo"].first(where: ready.contains) ?? "whisper-small"
    }

    /// Maps what the helper said to what the callers know. A model that is not downloaded says where to download it.
    /// `transcribing` is true for speech to text, whose missing model is said the way the Mac says it.
    static func translate(_ error: Error, transcribing: Bool = false) -> Error {
        guard let failure = error as? SpeechHelperError else { return error }
        switch failure.code {
        case "not_set_up":
            if transcribing { return OnDeviceSpeechError.unsupported("Voice input needs a speech-to-text model. Download Whisper in Settings > Models.") }
            return OnDeviceSpeechError.unsupported("On-device voice is not set up. Download the models in Settings, Models.")
        case "unsupported":
            return OnDeviceSpeechError.unsupported(failure.message)
        default:
            return OnDeviceSpeechError.failed(failure.message)
        }
    }

    package func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] {
        let name = await Self.resolve(model, helper: helper)
        let file = try writeWAV(samples)
        defer { try? FileManager.default.removeItem(at: file) }
        var fields: [String: Any] = ["wav": file.path, "model": name]
        let words = prompt()
        if !words.isEmpty { fields["prompt"] = words }
        let answer: [String: Any]
        do { answer = try await helper.request("transcribe", fields) } catch { throw Self.translate(error, transcribing: true) }
        return Self.segments(from: answer)
    }

    /// The helper's segments as `TimedSegment`s. Serbian written in Cyrillic becomes Latin, as on the Mac.
    static func segments(from answer: [String: Any]) -> [TimedSegment] {
        let code = (answer["language"] as? String) ?? ""
        let language = code.isEmpty ? nil : DictationLanguage(code: code)
        return (answer["segments"] as? [[String: Any]] ?? []).compactMap { item in
            guard var text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            if language == .serbian { text = SerbianScript.latin(text) }
            return TimedSegment(start: (item["start"] as? Double) ?? 0, end: (item["end"] as? Double) ?? 0, text: text,
                                noSpeechProb: (item["no_speech_prob"] as? Double), avgLogprob: (item["avg_logprob"] as? Double),
                                reportedLanguage: language)
        }
    }

    /// The host has no wake word.
    package func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment] {
        throw OnDeviceSpeechError.unsupported("The wake word runs in the desktop app, not on the server.")
    }

    package func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data {
        guard model == .supertonic3 else {
            throw OnDeviceSpeechError.unsupported("\(SpeechModelCatalog.model(model).name) is not available on this computer. Choose Supertonic-3 in Settings, Models.")
        }
        let helper = helper, folder = temporaryFolder
        let result = try await OnDeviceSynthesis.speak(text, limit: 70, synthesize: { piece in
            let out = folder.appendingPathComponent("ironpet-speech-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: out) }
            do {
                _ = try await helper.request("synthesize", ["text": piece, "voice": voice, "speed": speed, "lang": ReplyLanguage.tag(for: piece), "out": out.path])
            } catch {
                throw Self.translate(error)
            }
            return try Data(contentsOf: out)
        }, healthCheck: {
            let out = folder.appendingPathComponent("ironpet-speech-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: out) }
            do {
                _ = try await helper.request("synthesize", ["text": "Hello there.", "voice": voice, "speed": 1.0, "lang": "en", "out": out.path])
            } catch {
                throw Self.translate(error)
            }
        })
        return result.audio
    }

    package func releaseSpeech(except model: SpeechModelID) async {}

    private func writeWAV(_ samples: [Float]) throws -> URL {
        let file = temporaryFolder.appendingPathComponent("ironpet-speech-\(UUID().uuidString).wav")
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * 32767) }
        // Only the owner reads meeting audio while it waits for the helper in a shared temporary folder.
        guard FileManager.default.createFile(atPath: file.path, contents: WAV.encode(pcm, sampleRate: 16_000), attributes: [.posixPermissions: 0o600]) else {
            throw OnDeviceSpeechError.failed("The audio could not be written to the temporary folder.")
        }
        return file
    }
}
