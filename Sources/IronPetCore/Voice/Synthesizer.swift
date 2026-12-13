import Foundation
import IronPetKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why a speech request failed. Shown in Settings and in the chat, so each names the status or the cause.
package enum SpeechError: LocalizedError, Equatable {
    case invalidURL(String)
    case unreachable(String)
    case timedOut
    case http(status: Int, detail: String)
    case noAudio

    package var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "The voice server base URL \"\(url)\" is not a valid http(s) URL."
        case .unreachable(let reason):
            return "Could not reach the voice server: \(reason)"
        case .timedOut:
            return "The voice server did not answer in time (timed out)."
        case .http(let status, let detail):
            var message = "The voice server returned HTTP \(status)"
            if status == 401 || status == 403 { message += " (check the API key)" }
            if status == 404 { message += " (does it support /audio/speech?)" }
            return detail.isEmpty ? message + "." : message + ": " + detail
        case .noAudio:
            return "The voice server returned no audio or a broken response. For Kokoro, mlx-audio needs the misaki package: start it with "
                + "uvx --from \"mlx-audio[server]\" --with \"misaki[en]\" mlx_audio.server"
        }
    }
}

/// Client for the OpenAI speech API: a JSON `POST {baseUrl}/audio/speech` that answers with audio. Works with OpenAI
/// and local servers such as mlx-audio. Always asks for WAV, which `AVAudioPlayer` plays without decoding a stream.
package struct Synthesizer {
    package init(
        baseURL: String,
        model: String,
        voice: String,
        speed: Double = 1.0,
        apiKey: String? = nil,
        session: URLSession = .shared,
        timeout: TimeInterval = 60,
        onDevice: OnDeviceSpeech? = nil,
        onDeviceModel: SpeechModelID = .kokoro
    ) {
        self.onDevice = onDevice
        self.onDeviceModel = onDeviceModel
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.speed = speed
        self.apiKey = apiKey
        self.session = session
        self.timeout = timeout
    }

    package var baseURL: String
    package var model: String
    package var voice: String
    package var speed = 1.0
    /// Sent as `Authorization: Bearer` only when non-empty.
    package var apiKey: String?
    package var session: URLSession = .shared
    /// The first request after a server start loads the model, which takes a while.
    package var timeout: TimeInterval = 60
    /// When set, the models on this Mac speak and nothing is sent anywhere. Nil uses the server.
    package var onDevice: OnDeviceSpeech?
    /// The on-device model that speaks. Used only with `onDevice`. The user's choice, never picked from the text.
    package var onDeviceModel = SpeechModelID.kokoro

    /// The voices the on-device model offers: the American and British English packs that are downloaded with it.
    package static let kokoroVoices = [
        "af_alloy", "af_aoede", "af_bella", "af_heart", "af_jessica", "af_kore", "af_nicole", "af_nova", "af_river",
        "af_sarah", "af_sky", "am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx",
        "am_puck", "am_santa", "bf_alice", "bf_emma", "bf_isabella", "bf_lily", "bm_daniel", "bm_fable",
        "bm_george", "bm_lewis",
    ]

    /// The voices of Supertonic-3: five female and five male presets (`F1` to `F5`, `M1` to `M5`).
    package static let supertonicVoices = ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"]

    /// The voices an on-device model offers. Kokoro's list is the default for any other model.
    package static func onDeviceVoices(for model: SpeechModelID) -> [String] {
        model == .supertonic3 ? supertonicVoices : kokoroVoices
    }

    /// The voice used when the saved one is not one of the model's voices, such as after the user switches models.
    package static func defaultOnDeviceVoice(for model: SpeechModelID) -> String {
        model == .supertonic3 ? "M1" : "af_heart"
    }

    package func speak(_ text: String) async throws -> Data {
        if let onDevice {
            let voice = Self.onDeviceVoices(for: onDeviceModel).contains(voice) ? voice : Self.defaultOnDeviceVoice(for: onDeviceModel)
            let audio = try await onDevice.requireEngine().synthesize(text, voice: voice, speed: speed, model: onDeviceModel)
            guard audio.count > 44 else { throw SpeechError.noAudio }
            return audio
        }
        var request = try makeRequest(path: "/audio/speech")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "input": text, "voice": voice, "speed": speed, "response_format": "wav",
        ])
        let data = try await send(request)
        // mlx-audio that cannot load Kokoro (no misaki) may answer 200 with an empty body; see also `send`.
        guard data.count > 44 else { throw SpeechError.noAudio }
        return data
    }

    /// The model's voice names from mlx-audio's `GET /audio/voices?model=`. Empty when the server has no such
    /// endpoint (OpenAI), so the caller falls back to a text field.
    package func voices() async -> [String] {
        if onDevice != nil { return Self.onDeviceVoices(for: onDeviceModel) }
        guard var request = try? makeRequest(path: "/audio/voices"), let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        components.queryItems = [URLQueryItem(name: "model", value: model)]
        request.url = components.url
        guard let data = try? await send(request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }
    }

    private static let accents: [Character: String] = [
        "a": "American", "b": "British", "e": "Spanish", "f": "French", "h": "Hindi",
        "i": "Italian", "j": "Japanese", "p": "Portuguese", "z": "Mandarin",
    ]

    /// Kokoro names its voices `<accent><gender>_<name>`, such as `am_puck`; those read as "Puck (American, male)".
    /// Supertonic's `F1` to `M5` read as "Female 1" to "Male 5". Any other name is shown as it is.
    package static func label(for voice: String) -> String {
        if supertonicVoices.contains(voice), let number = voice.last {
            return "\(voice.first == "F" ? "Female" : "Male") \(number)"
        }
        let parts = voice.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, parts[0].count == 2, !parts[1].isEmpty,
              let accent = accents[parts[0].first!],
              let gender = ["f": "female", "m": "male"][String(parts[0].last!)] else { return voice }
        return "\(parts[1].prefix(1).uppercased() + parts[1].dropFirst()) (\(accent), \(gender))"
    }

    package func makeRequest(path: String) throws -> URLRequest {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + path),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil
        else { throw SpeechError.invalidURL(baseURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw SpeechError.timedOut
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .cannotParseResponse {
            // A 200 cut off mid-stream, such as mlx-audio failing to load Kokoro after sending the headers.
            throw SpeechError.noAudio
        } catch let error as URLError {
            throw SpeechError.unreachable(Transcriber.describe(error, host: request.url?.host(), port: request.url?.port))
        }
        guard let http = response as? HTTPURLResponse else { throw SpeechError.noAudio }
        guard (200..<300).contains(http.statusCode) else {
            throw SpeechError.http(status: http.statusCode, detail: Transcriber.snippet(of: data))
        }
        return data
    }
}
