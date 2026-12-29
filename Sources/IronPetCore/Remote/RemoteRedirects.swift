import Foundation

/// The redirect half of a browser sign-in when the desktop app is on another computer. The app listens on its own loopback address
/// and sends it as `redirect`. The server registers that address with the service, keeps the PKCE verifier and does the token exchange.
/// The browser lands on the app's listener, and the app hands the callback address to `POST /v1/redirects/:id`. The app sees the
/// one-time code and nothing that makes it useful.
package final class RelayedRedirect: ComposioRedirectListener, @unchecked Sendable { // The fields are touched only under `lock`.
    private struct Failure: LocalizedError {
        var errorDescription: String?
    }

    private let lock = NSLock()
    private let redirect: URL
    private let timeout: TimeInterval
    private var outcome: Result<URL, Error>?
    private var waiting: CheckedContinuation<URL, Error>?
    private var timer: Task<Void, Never>?

    fileprivate init(redirect: URL, timeout: TimeInterval) {
        self.redirect = redirect
        self.timeout = timeout
    }

    /// Answers the address the desktop app listens on, and starts the time limit.
    package func start() async throws -> String {
        let seconds = timeout
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.end(.failure(Failure(errorDescription: "The sign-in was not finished in time.")))
        }
        lock.withLock { timer = task }
        // A relay that ended before it started has nothing to wait for.
        if lock.withLock({ outcome != nil }) { task.cancel() }
        return redirect.absoluteString
    }

    /// `result()` that ends the relay when the task that waits for it is cancelled, so a cancelled sign-in does not leave it open.
    package func resultUntilCancelled() async throws -> URL {
        try await withTaskCancellationHandler { try await result() } onCancel: { cancel() }
    }

    package func result() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(with: outcome)
            } else {
                waiting = continuation
                lock.unlock()
            }
        }
    }

    package func cancel() {
        end(.failure(Failure(errorDescription: "The sign-in was cancelled.")))
    }

    fileprivate var isFinished: Bool { lock.withLock { outcome != nil } }

    /// Hands over the callback. False when the relay already ended.
    fileprivate func deliver(_ url: URL) -> Bool { end(.success(url)) }

    /// True when `url` is the registered address: same scheme, host, port and path. The query carries the code and is not compared.
    fileprivate func accepts(_ url: URL) -> Bool {
        guard let given = URLComponents(url: url, resolvingAgainstBaseURL: false), let want = URLComponents(url: redirect, resolvingAgainstBaseURL: false) else { return false }
        return given.scheme == want.scheme && given.host == want.host && given.port == want.port && given.path == want.path
            && given.user == nil && given.password == nil
    }

    @discardableResult private func end(_ result: Result<URL, Error>) -> Bool {
        let (first, continuation, task): (Bool, CheckedContinuation<URL, Error>?, Task<Void, Never>?) = lock.withLock {
            guard outcome == nil else { return (false, nil, nil) }
            outcome = result
            defer { waiting = nil; timer = nil }
            return (true, waiting, timer)
        }
        guard first else { return false }
        task?.cancel()
        continuation?.resume(with: result)
        return true
    }
}

/// The relayed sign-ins of the desktop apps on other computers, and the Composio sign-in that is waiting, so `DELETE /v1/composio/sign-in`
/// can end it. A relay finishes once and expires after `timeout` seconds. The registry keeps the last 20, like `RemoteSignIns`.
@MainActor
package final class RemoteRedirects {
    private struct Entry {
        var device: String
        var listener: RelayedRedirect
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let timeout: TimeInterval
    private var composioListener: (any ComposioRedirectListener)?

    package init(timeout: TimeInterval = 300) {
        self.timeout = timeout
    }

    /// The `redirect` of a request body: nil when it has none, `400` unless it is exactly `http://127.0.0.1:<port>/callback` with a port from 1024 to 65535.
    package nonisolated static func redirect(in body: [String: Any]) throws -> URL? {
        guard let raw = body["redirect"], !(raw is NSNull) else { return nil }
        let message = "redirect must be http://127.0.0.1:<port>/callback with a port from 1024 to 65535"
        guard let text = raw as? String, text.count <= 100, let parts = URLComponents(string: text), let url = parts.url,
              parts.scheme == "http", parts.host == "127.0.0.1", let port = parts.port, (1024...65535).contains(port), parts.path == "/callback",
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else {
            throw RemoteFailure.invalid(message)
        }
        return url
    }

    /// The `redirect` of the ChatGPT sign-in: nil when the body has none, `400` unless it is exactly OpenAI's registered address,
    /// `http://localhost:1455/auth/callback`. The desktop app listens on that port of its own computer.
    package nonisolated static func chatGPTRedirect(in body: [String: Any]) throws -> URL? {
        guard let raw = body["redirect"], !(raw is NSNull) else { return nil }
        guard let text = raw as? String, text == ChatGPTOAuth.redirectURI, let url = URL(string: text) else {
            throw RemoteFailure.invalid("redirect must be \(ChatGPTOAuth.redirectURI)")
        }
        return url
    }

    /// Registers a relay for `device` and answers its id and the listener to sign in with.
    package func relay(device: String, redirect: URL) -> (id: String, listener: RelayedRedirect) {
        let id = UUID().uuidString
        let listener = RelayedRedirect(redirect: redirect, timeout: timeout)
        entries[id] = Entry(device: device, listener: listener)
        order.append(id)
        while order.count > 20 {
            let dropped = order.removeFirst()
            entries[dropped]?.listener.cancel()
            entries[dropped] = nil
        }
        return (id, listener)
    }

    /// `POST /v1/redirects/:id`. `404` when the relay is unknown or another device started it, `409` when it already ended, `400` when
    /// `url` is not the registered address. The messages never repeat the address, which carries the one-time code.
    package func finish(id: String, device: String, url: String?) throws {
        guard let entry = entries[id], entry.device == device else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no sign-in is waiting for this callback")
        }
        guard !entry.listener.isFinished else {
            throw RemoteFailure(status: 409, code: APIError.Code.conflict.rawValue, message: "this sign-in has already ended")
        }
        guard let url, url.count <= 4096, let parsed = URL(string: url), entry.listener.accepts(parsed) else {
            throw RemoteFailure.invalid("url must be the address the browser was sent to")
        }
        guard entry.listener.deliver(parsed) else {
            throw RemoteFailure(status: 409, code: APIError.Code.conflict.rawValue, message: "this sign-in has already ended")
        }
    }

    private var agentListeners: [String: RelayedRedirect] = [:]

    /// Remembers the relay of the sign-in of Settings, General (`claude` or `chatgpt`) and ends the one before it.
    package func setAgentSignIn(_ kind: String, _ listener: RelayedRedirect) {
        agentListeners[kind]?.cancel()
        agentListeners[kind] = listener
    }

    /// Whether `listener` is the relay of the sign-in that is current.
    package func isCurrentAgentSignIn(_ kind: String, _ listener: RelayedRedirect) -> Bool { agentListeners[kind] === listener }

    /// Ends the relay of that sign-in. Nothing happens when none waits.
    package func cancelAgentSignIn(_ kind: String) {
        agentListeners[kind]?.cancel()
        agentListeners[kind] = nil
    }

    /// Remembers the listener of the Composio sign-in that starts now.
    package func setComposio(_ listener: any ComposioRedirectListener) { composioListener = listener }

    /// Ends the Composio sign-in that is waiting, local or relayed. Nothing happens when none is.
    package func cancelComposio() {
        composioListener?.cancel()
        composioListener = nil
    }
}
