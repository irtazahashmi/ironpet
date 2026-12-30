import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The parts of the voice agent that a server with no desktop adapters of its own needs (the Windows server). Its agent never touches
/// the server's computer: every run acts through the tool channel of a desktop app, so the base screen refuses every call.
package enum DesktopHostAgent {
    /// What the base screen answers. A run that reaches it has no desktop app to act on.
    package static let refusalText = "the voice agent acts through the desktop app on this computer"
}

/// The calls of the base screen of a server with no adapters: each one fails with `DesktopHostAgent.refusalText`.
@MainActor
package final class RefusingDeviceCalls: DeviceDesktopCalls {
    package private(set) var refused = 0

    package init() {}

    package func call(_ name: String, _ arguments: [String: Any]) async throws -> DeviceDesktopReply {
        refused += 1
        throw DeviceDesktopFailure.failed(DesktopHostAgent.refusalText)
    }
}

/// The voice agent's speech to text on a server that has the speech models of its own computer (`OnDeviceSpeech.shared`).
package enum DesktopHostSpeech {
    /// What the request says when the choice is this computer's models and none is downloaded.
    package static let missingModel = "Download a speech model in Settings, Models, or add a voice key."

    /// The words of a recording. The agent's own choice decides, as on the Mac: a speech server when the Desktop agent settings name
    /// one (with the key picked for it, else the Voice key). Otherwise the Voice settings decide, as for every other recording on this
    /// server: no voice key means the models of this computer, and a voice key means the configured server.
    package static func transcribe(_ clip: Data, config: Config, voiceKey: VoiceKey, pickedKey: String?, onDevice: OnDeviceSpeech = .shared) async throws -> String {
        switch DesktopSTT.engine(for: config.desktopControl) {
        case .server(let baseURL, let model):
            if let problem = DesktopSTT.problem(.server(baseURL: baseURL, model: model), parakeet: .ready) { throw DesktopAgentRunnerError.failed(problem) }
            let key = DesktopSpeechKey.load(picked: pickedKey, voiceKey: voiceKey)
            return try await Transcriber(baseURL: baseURL, model: model, apiKey: key, timeout: 30, usageFeature: .desktopTranscription).transcribe(wav: clip)
        case .device:
            var transcriber = Transcriber.configured(config.voice, apiKey: voiceKey.load(), timeout: 30, usageFeature: .desktopTranscription)
            if transcriber.onDevice != nil {
                guard onDevice.engine != nil else { throw DesktopAgentRunnerError.failed(missingModel) }
                transcriber.onDevice = onDevice
            }
            return try await transcriber.transcribe(wav: clip)
        }
    }
}

/// A model transport for a platform whose `URLSession` has no byte stream (Windows): it reads the whole answer, then hands it out one
/// line at a time. A model turn arrives later than a streamed one, and the lines are the same.
package struct WholeBodyDesktopTransport: DesktopModelTransport {
    package init() {}

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 120
        return URLSession(configuration: configuration)
    }()

    package func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body
        let (data, response) = try await Self.session.data(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: data, as: UTF8.self)
        let lines = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) { continuation.yield(String(line)) }
            continuation.finish()
        }
        return DesktopHTTPStream(status: status, lines: lines)
    }

    package func warm(_ url: URL) async {}
}
