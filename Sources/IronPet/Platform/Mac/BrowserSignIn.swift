import AppKit
import IronPetCore
import Network

/// The browser half of a sign-in, to Composio or to an app's own server. It listens on a free port of 127.0.0.1 for the one redirect the sign-in page makes,
/// opens the page in the default browser, and hands back the address it was sent to. Nothing else is accepted, and the listener
/// closes after the first answer or after `timeout` seconds.
final class BrowserSignIn: @unchecked Sendable { // `listener`, `waiting` and `result` are touched only on `queue`.
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    private let queue = DispatchQueue(label: "ironpet.browser-sign-in")
    private let timeout: TimeInterval
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var waiting: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?

    init(timeout: TimeInterval = 300) {
        self.timeout = timeout
    }

    /// The pair `ComposioAPI.signIn` and `ConnectionsAPI.connectDirect` take.
    static func browser() -> ComposioAPI.Browser {
        let flow = BrowserSignIn()
        return ComposioAPI.Browser(redirect: { try await flow.start() }, authorize: { try await flow.open($0) })
    }

    /// Starts listening and returns the redirect address to register.
    func start() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                    let listener = try NWListener(using: parameters)
                    var answered = false
                    listener.stateUpdateHandler = { [weak self] state in
                        guard !answered else { return }
                        switch state {
                        case .ready:
                            answered = true
                            self?.port = listener.port?.rawValue ?? 0
                            continuation.resume(returning: "http://127.0.0.1:\(self?.port ?? 0)/callback")
                        case .failed(let error):
                            answered = true
                            continuation.resume(throwing: error)
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                    self.listener = listener
                    listener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Opens `url` and waits for the redirect.
    func open(_ url: URL) async throws -> URL {
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.result {
                    self.listener?.cancel()
                    return continuation.resume(with: result)
                }
                self.waiting = continuation
                self.queue.asyncAfter(deadline: .now() + self.timeout) { self.finish(.failure(Failure(errorDescription: "The sign-in was not finished in time."))) }
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first else { return connection.cancel() }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix("/callback"), let url = URL(string: "http://127.0.0.1:\(self.port)\(parts[1])") else {
                self.reply(connection, status: "404 Not Found", body: "")
                return
            }
            self.reply(connection, status: "200 OK", body: "<!doctype html><meta charset=utf-8><title>IronPet</title><body style=\"font-family:-apple-system;padding:3em\"><h3>You can close this tab.</h3>Return to IronPet.")
            self.finish(.success(url))
        }
    }

    private func reply(_ connection: NWConnection, status: String, body: String) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func finish(_ outcome: Result<URL, Error>) {
        guard result == nil else { return }
        result = outcome
        listener?.cancel()
        if let waiting { self.waiting = nil; waiting.resume(with: outcome) }
    }
}
