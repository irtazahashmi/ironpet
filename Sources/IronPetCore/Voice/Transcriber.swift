import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit

/// Why a transcription request failed. The messages are shown in the chat, so each names the status or the cause.
package enum TranscriptionError: LocalizedError, Equatable {
    case invalidURL(String)
    case unreachable(String)
    case timedOut
    case http(status: Int, detail: String)
    case malformedResponse

    package var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "The transcription base URL \"\(url)\" is not a valid http(s) URL."
        case .unreachable(let reason):
            return "Could not reach the transcription server: \(reason)"
        case .timedOut:
            return "The transcription server did not answer in time (timed out)."
        case .http(let status, let detail):
            var message = "The transcription server returned HTTP \(status)"
            if status == 401 || status == 403 { message += " (check the API key)" }
            return detail.isEmpty ? message + "." : message + ": " + detail
        case .malformedResponse:
            return "The transcription server's reply was not the expected JSON with a \"text\" field."
        }
    }
}

/// Client for the OpenAI transcription API: a multipart `POST {baseUrl}/audio/transcriptions`. Works with OpenAI,
/// Groq and local servers such as mlx-audio, which is why `response_format` is always sent: mlx-audio defaults to
/// `ndjson`.
package struct Transcriber {
    package init(
        baseURL: String,
        model: String,
        apiKey: String? = nil,
        session: URLSession = .shared,
        timeout: TimeInterval = 120,
        usageFeature: UsageFeature? = nil,
        usageStore: UsageStore? = nil,
        prompt: String? = nil,
        onDevice: OnDeviceSpeech? = nil,
        onDeviceModel: SpeechModelID = .parakeetUltra,
        removeFillerWords: Bool = true
    ) {
        self.removeFillerWords = removeFillerWords
        self.onDevice = onDevice
        self.onDeviceModel = onDeviceModel
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.session = session
        self.timeout = timeout
        self.usageFeature = usageFeature
        self.usageStore = usageStore
        self.prompt = prompt
    }

    package var baseURL: String
    package var model: String
    /// Sent as `Authorization: Bearer` only when non-empty. Servers without auth ignore it.
    package var apiKey: String?
    package var session: URLSession = .shared
    package var timeout: TimeInterval = 120
    /// The feature whose Usage tab entry a successful request counts under. Nil (connection tests) records nothing.
    package var usageFeature: UsageFeature?
    /// Where usage goes. Nil uses the app's `UsageStore.shared`.
    package var usageStore: UsageStore?
    /// Sent as the `prompt` field when non-empty, so Whisper-style servers lean toward these spellings. Servers that do not
    /// know the field ignore it. Nil sends nothing, as before.
    package var prompt: String?
    /// Spells known terms in each meeting segment, after the filler words are gone. Nil leaves the text as it is. `withVocabulary` sets it.
    package var correct: (@Sendable (String) async -> String)?
    /// When set, audio is transcribed by the models on this Mac and nothing is sent anywhere. Nil uses the server.
    package var onDevice: OnDeviceSpeech?
    /// The on-device engine. Used only with `onDevice`.
    package var onDeviceModel = SpeechModelID.parakeetUltra
    /// Final text goes through `TranscriptCleanup`. It is the one place every Mac engine's text passes: the server, the on-device
    /// model and a streamed clip. The wake word listens to the engine directly and is not cleaned.
    package var removeFillerWords: Bool

    /// The transcriber for `voice`: on-device when the user chose it, the server at `voice.baseUrl` otherwise.
    package static func configured(
        _ voice: Config.Voice, apiKey: String?, timeout: TimeInterval = 120,
        usageFeature: UsageFeature? = nil, prompt: String? = nil
    ) -> Transcriber {
        Transcriber(baseURL: voice.baseUrl, model: voice.model, apiKey: apiKey, timeout: timeout,
                    usageFeature: usageFeature, prompt: prompt,
                    onDevice: voice.provider == .onDevice ? OnDeviceSpeech.shared : nil,
                    onDeviceModel: voice.transcriptionModel,
                    removeFillerWords: voice.removeFillerWords)
    }

    /// A voice note. Asks for timed segments and drops the ones the audio does not support (see `SegmentFilter`), so
    /// silence does not come back as "Thank you.". Falls back to plain `json` the same way `transcribeSegments` does.
    package func transcribe(wav: Data) async throws -> String {
        let segments = try await segments(of: wav, filename: "voice-note.wav", mime: "audio/wav")
        return Self.joined(segments)
    }

    /// Any audio file the server can read, such as a Telegram voice message (OGG/Opus). `mime` is the file's type.
    /// The silence filter needs the samples, which only a 16-bit PCM WAV gives. Other formats are sent as plain
    /// `json` and transcribed unfiltered.
    package func transcribe(audio: Data, filename: String, mime: String) async throws -> String {
        if onDevice != nil, WAV.samples(of: audio).isEmpty {
            throw OnDeviceSpeechError.unsupported("On-device voice reads WAV audio only. Convert \(filename) to WAV first.")
        }
        if !WAV.samples(of: audio).isEmpty {
            return Self.joined(try await segments(of: audio, filename: filename, mime: mime))
        }
        let data = try await send(wav: audio, format: "json", filename: filename, mime: mime)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else { throw TranscriptionError.malformedResponse }
        let reported = (object["language"] as? String).flatMap { DictationLanguage(code: $0) }
        return TranscriptCleanup.cleanAutomatically(text.trimmingCharacters(in: .whitespacesAndNewlines), reported: reported, enabled: removeFillerWords)
    }

    /// Runs the on-device model and applies the same silence checks as the server path.
    private func localSegments(of wav: Data, onDevice: OnDeviceSpeech) async throws -> [TimedSegment] {
        let engine = try onDevice.requireEngine()
        let samples = WAV.floatSamples(of: wav)
        guard !samples.isEmpty else { return [] }
        return cleaned(SegmentFilter.filter(try await engine.transcribe(samples: samples, model: onDeviceModel), wav: wav))
    }

    /// The language comes from the engine or the text, never from a setting (`TranscriptLanguage`).
    private func cleaned(_ segments: [TimedSegment]) -> [TimedSegment] {
        TranscriptCleanup.cleanAutomatically(segments, enabled: removeFillerWords)
    }

    private func segments(of wav: Data, filename: String, mime: String) async throws -> [TimedSegment] {
        if let onDevice { return try await localSegments(of: wav, onDevice: onDevice) }
        let data = try await sendPreferringSegments(wav: wav, filename: filename, mime: mime)
        var kept = SegmentFilter.filter(try Self.parseSegments(data), wav: wav)
        // A text-only answer is one untimed segment that the filter cannot check, so check the whole clip.
        let samples = WAV.samples(of: wav)
        if kept.count == 1, kept[0].end <= kept[0].start, !samples.isEmpty,
           SegmentFilter.rms(samples[...]) < SegmentFilter.silentRMS {
            kept = []
        }
        return cleaned(kept)
    }

    private static func joined(_ segments: [TimedSegment]) -> String {
        segments.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendPreferringSegments(wav: Data, filename: String, mime: String) async throws -> Data {
        do {
            return try await send(wav: wav, format: "verbose_json", filename: filename, mime: mime)
        } catch TranscriptionError.http(let status, _) where status == 400 || status == 422 {
            return try await send(wav: wav, format: "json", filename: filename, mime: mime)
        }
    }

    /// Meeting chunks: asks for `verbose_json` to get timed segments. A server that rejects it (OpenAI's
    /// `gpt-4o-*-transcribe` models answer 400) gets one retry with plain `json`. A server that answers with only
    /// `text` (mlx-audio does for Parakeet) yields one segment at the start of the chunk.
    package func transcribeSegments(wav: Data) async throws -> [TimedSegment] {
        let segments: [TimedSegment]
        if let onDevice {
            segments = try await localSegments(of: wav, onDevice: onDevice)
        } else {
            let data = try await sendPreferringSegments(wav: wav, filename: "meeting.wav", mime: "audio/wav")
            segments = cleaned(SegmentFilter.filter(try Self.parseSegments(data), wav: wav))
        }
        return await corrected(segments)
    }

    /// The segments with `correct` applied to each text. A segment whose text is empty is left alone.
    private func corrected(_ segments: [TimedSegment]) async -> [TimedSegment] {
        guard let correct else { return segments }
        var result = segments
        for index in result.indices where !result[index].text.isEmpty {
            result[index].text = await correct(result[index].text)
        }
        return result
    }

    /// This transcriber for a meeting: the word list and the names memory knows go to the server as the `prompt`, and each segment
    /// is corrected with them, as dictation does (`VoiceVocabulary`).
    @MainActor
    package func withVocabulary(_ vocabulary: VoiceVocabulary? = nil) -> Transcriber {
        let vocabulary = vocabulary ?? VoiceVocabulary.shared
        var copy = self
        copy.prompt = vocabulary.prompt()
        copy.correct = { await vocabulary.correct($0) }
        return copy
    }

    /// Reads Whisper-style `segments` and Parakeet-style `sentences` (each with `start`, `end`, `text`), from one JSON
    /// object or from newline-delimited JSON. With neither, the whole `text` becomes one segment at 0.
    /// The response as one JSON object, or as newline-delimited JSON objects.
    package static func jsonObjects(_ data: Data) -> [[String: Any]] {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return [object] }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    package static func parseSegments(_ data: Data) throws -> [TimedSegment] {
        let objects = jsonObjects(data)
        guard !objects.isEmpty else { throw TranscriptionError.malformedResponse }
        var timed: [TimedSegment] = []
        var text: String?
        for object in objects {
            let reported = (object["language"] as? String).flatMap { DictationLanguage(code: $0) }
            if let value = object["text"] as? String { text = (text ?? "") + value }
            let list = (object["segments"] as? [[String: Any]]) ?? (object["sentences"] as? [[String: Any]]) ?? []
            for item in list {
                guard let words = item["text"] as? String,
                      let start = (item["start"] as? NSNumber)?.doubleValue else { continue }
                let end = (item["end"] as? NSNumber)?.doubleValue ?? start
                timed.append(TimedSegment(start: start, end: max(start, end),
                                          text: words.trimmingCharacters(in: .whitespacesAndNewlines),
                                          noSpeechProb: (item["no_speech_prob"] as? NSNumber)?.doubleValue,
                                          avgLogprob: (item["avg_logprob"] as? NSNumber)?.doubleValue,
                                          reportedLanguage: reported))
            }
        }
        if !timed.isEmpty { return timed }
        guard let text else { throw TranscriptionError.malformedResponse }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let reported = objects.lazy.compactMap { ($0["language"] as? String).flatMap { DictationLanguage(code: $0) } }.first
        return trimmed.isEmpty ? [] : [TimedSegment(start: 0, end: 0, text: trimmed, reportedLanguage: reported)]
    }

    /// One multipart POST. Returns the body of a 2xx answer.
    private func send(wav: Data, format: String, filename: String, mime: String = "audio/wav") async throws -> Data {
        var request = try makeRequest()
        let boundary = "ironpet-" + UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let body = Self.multipartBody(boundary: boundary, wav: wav, model: model, format: format, filename: filename, mime: mime, prompt: prompt)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: body)
        } catch let error as URLError where error.code == .timedOut {
            throw TranscriptionError.timedOut
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw TranscriptionError.unreachable(Self.describe(error, host: request.url?.host(), port: request.url?.port))
        }
        guard let http = response as? HTTPURLResponse else { throw TranscriptionError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TranscriptionError.http(status: http.statusCode, detail: Self.snippet(of: data))
        }
        recordUsage(data)
        return data
    }

    /// Stores what the provider reported for this request. A response with no usage and no `duration` records nothing:
    /// ironpet does not measure the audio itself.
    private func recordUsage(_ data: Data) {
        guard let feature = usageFeature, let store = usageStore ?? UsageStore.shared, let usage = TranscriptionUsage.parse(data) else { return }
        store.record(usage.event(feature: feature, model: model))
    }

    package func makeRequest() throws -> URLRequest {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/audio/transcriptions"),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil
        else { throw TranscriptionError.invalidURL(baseURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    package static func multipartBody(boundary: String, wav: Data, model: String, format: String = "json",
                              filename: String = "voice-note.wav", mime: String = "audio/wav", prompt: String? = nil) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("response_format", format)
        if let prompt, !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n"
            + "Content-Type: \(mime)\r\n\r\n").utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    package static func describe(_ error: URLError, host: String?, port: Int?) -> String {
        let place = [host, port.map(String.init)].compactMap { $0 }.joined(separator: ":")
        switch error.code {
        case .cannotConnectToHost:
            return "connection refused at \(place). Is the server running?"
        case .networkConnectionLost:
            return "connection to \(place) was lost."
        case .cannotFindHost, .dnsLookupFailed:
            return "cannot find host \(host ?? "")."
        case .notConnectedToInternet:
            return "no network connection."
        default:
            return error.localizedDescription
        }
    }

    /// The start of an error body, which servers usually send as JSON or plain text.
    package static func snippet(of data: Data) -> String {
        let text = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let message = object["error"] as? String ?? object["detail"] as? String ?? object["message"] as? String { return message }
        }
        return text
    }
}
