import Foundation
import IronPetCore

/// Streams a model answer over `URLSession`, one line at a time.
package struct URLSessionDesktopTransport: DesktopModelTransport {
    package init() {}

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }()

    package func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body
        let (bytes, response) = try await Self.session.bytes(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let work = Task {
                do {
                    #if DEBUG
                    // IRONPET_DESKTOP_STALL=first or after:<n> stops the lines there and keeps the connection open, to reproduce a stall.
                    let stall = DesktopStallSwitch(ProcessInfo.processInfo.environment[DesktopStallSwitch.variable])
                    var passed = 0
                    for try await line in bytes.lines {
                        if let stall, passed >= stall.lines {
                            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                            return
                        }
                        continuation.yield(line)
                        passed += 1
                    }
                    #else
                    for try await line in bytes.lines { continuation.yield(line) }
                    #endif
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
    package func warm(_ url: URL) async {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        _ = try? await Self.session.data(for: request)
    }
}
