import Foundation
import IronPetCore

/// Streams a model answer over `URLSession`, one line at a time.
struct URLSessionDesktopTransport: DesktopModelTransport {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }()

    func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body
        let (bytes, response) = try await Self.session.bytes(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let work = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
        return DesktopHTTPStream(status: status, lines: lines)
    }

    /// A HEAD request opens the TLS connection while the user is still talking, so the first model request does not pay for it.
    func warm(_ url: URL) async {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        _ = try? await Self.session.data(for: request)
    }
}
