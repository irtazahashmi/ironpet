import AppKit
import IronPetCore
import Network

/// The browser half of "Sign in with ChatGPT". Listens on `127.0.0.1:1455` for the one OAuth redirect
/// (`/auth/callback`) from `auth.openai.com`, opens the authorization page in the default browser, and returns
/// the callback URL. Closes immediately after the first matching request, on cancellation, or after `timeout` seconds.
final class ChatGPTBrowserSignIn: @unchecked Sendable { // `listener`, `waiting` and `result` are touched only on `queue`.
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    private let queue = DispatchQueue(label: "ironpet.chatgpt-sign-in")
    private let timeout: TimeInterval
    private let port: UInt16
    private var listener: NWListener?
    private var waiting: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?

    init(port: UInt16 = ChatGPTOAuth.redirectPort, timeout: TimeInterval = 300) {
        self.port = port
        self.timeout = timeout
    }

    /// The `ChatGPTAccount.Browser` pair used by `ChatGPTAccount.signIn`.
    static func browser() -> ChatGPTAccount.Browser {
        let flow = ChatGPTBrowserSignIn()
        return ChatGPTAccount.Browser(redirect: { try await flow.start() }, authorize: { try await flow.open($0) })
    }

    /// Starts listening on `127.0.0.1:1455` and returns `http://localhost:1455/auth/callback`.
    func start() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                        throw Failure(errorDescription: "Invalid OAuth callback port \(self.port).")
                    }
                    let parameters = NWParameters.tcp
                    parameters.allowLocalEndpointReuse = true
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
                    let listener = try NWListener(using: parameters)
                    var answered = false
                    listener.stateUpdateHandler = { [weak self] state in
                        guard !answered else { return }
                        switch state {
                        case .ready:
                            answered = true
                            continuation.resume(returning: ChatGPTOAuth.redirectURI)
                        case .failed(let error):
                            answered = true
                            self?.listener?.cancel()
                            continuation.resume(throwing: Failure(errorDescription: "Could not listen on localhost:\(self?.port ?? 1455) for ChatGPT sign-in (\(error.localizedDescription)). Close any other ChatGPT login window and try again."))
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                    self.listener = listener
                    listener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: Failure(errorDescription: "Could not start the local ChatGPT sign-in listener: \(error.localizedDescription)"))
                }
            }
        }
    }

    /// Opens `url` in the default browser and waits for the loopback redirect.
    func open(_ url: URL) async throws -> URL {
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result {
                        self.listener?.cancel()
                        return continuation.resume(with: result)
                    }
                    self.waiting = continuation
                    self.queue.asyncAfter(deadline: .now() + self.timeout) {
                        self.finish(.failure(Failure(errorDescription: "ChatGPT sign-in was not finished in time.")))
                    }
                }
            }
        } onCancel: {
            self.queue.async {
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data,
                  let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first else {
                return connection.cancel()
            }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix(ChatGPTOAuth.callbackPath),
                  let url = URL(string: "http://localhost:\(self.port)\(parts[1])") else {
                self.reply(connection, status: "404 Not Found", body: "")
                return
            }
            self.reply(connection, status: "200 OK",
                       body: "<!doctype html><meta charset=utf-8><title>IronPet</title><body style=\"font-family:-apple-system;padding:3em\"><h3>You can close this tab.</h3>Return to IronPet.")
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
        if let waiting {
            self.waiting = nil
            waiting.resume(with: outcome)
        }
    }
}
