import Foundation

/// One message of the agent's own small context. The loop owns the history and the provider turns it into its wire format, so a
/// provider holds no state between turns and part 4 can add OpenAI and Codex behind the same protocol.
package enum DesktopMessage: @unchecked Sendable {
    /// The request with the first tree.
    case user(String)
    /// What the model said and the calls it made, in order.
    case assistant(text: String, calls: [DesktopToolCall])
    /// The result of every call of the last turn, then the screen as it is now, and a screenshot when one is owed.
    case results([Result], screen: String, image: Data?)

    package struct Result: @unchecked Sendable {
        package var call: DesktopToolCall
        package var outcome: DesktopToolResult

        package init(call: DesktopToolCall, outcome: DesktopToolResult) {
            self.call = call
            self.outcome = outcome
        }
    }
}

/// How one model turn ended.
package struct DesktopTurn: @unchecked Sendable {
    package var text: String
    package var calls: [DesktopToolCall]
    package var stopReason: String
    /// Seconds from sending the request to the response headers.
    package var headers: TimeInterval
    /// Seconds from sending the request to the first complete tool call. Nil when the turn made none.
    package var firstCall: TimeInterval?
    /// Seconds from sending the request to the end of the stream.
    package var total: TimeInterval
    /// The tokens the provider reported for this request. Nil when it reports none (the ChatGPT plan through Codex).
    package var usage: DesktopUsage?
    /// What this request cost in USD, from the saved price list. Nil when the usage or the price is not known.
    package var cost: Double?

    package init(text: String, calls: [DesktopToolCall], stopReason: String, headers: TimeInterval, firstCall: TimeInterval?, total: TimeInterval,
                 usage: DesktopUsage? = nil, cost: Double? = nil) {
        self.usage = usage
        self.cost = cost
        self.text = text
        self.calls = calls
        self.stopReason = stopReason
        self.headers = headers
        self.firstCall = firstCall
        self.total = total
    }
}

package struct DesktopProviderError: LocalizedError, Equatable {
    package var message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

/// A model that drives the desktop. `turn` sends the history and streams the answer. It calls `run` for each tool call the moment
/// that call has finished streaming, while the model keeps writing, and returns when the stream ends. The loop executes the call in
/// `run` and keeps its result, so the provider never sees it until the next turn's history.
package protocol DesktopModelProvider: Sendable {
    /// What the pill and the log call this model.
    var name: String { get }
    func turn(history: [DesktopMessage], system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn
    /// Opens the connection early, while the user is still talking.
    func warm() async
    /// The most model turns one request may take, or nil for the loop's own limit.
    var turnLimit: Int? { get }
}

extension DesktopModelProvider {
    package func warm() async {}
    package var turnLimit: Int? { nil }
}

/// An HTTP request for a streamed model answer.
package struct DesktopHTTPRequest: Sendable {
    package var url: URL
    package var headers: [String: String]
    package var body: Data

    package init(url: URL, headers: [String: String], body: Data) {
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A streamed HTTP answer: the status, and the lines of the body as they arrive. The Mac one is `URLSession.bytes`, which Linux's
/// Foundation does not have, so the core only asks for lines.
package struct DesktopHTTPStream: @unchecked Sendable {
    package var status: Int
    package var lines: AsyncThrowingStream<String, Error>

    package init(status: Int, lines: AsyncThrowingStream<String, Error>) {
        self.status = status
        self.lines = lines
    }
}

package protocol DesktopModelTransport: Sendable {
    func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream
    /// Opens the TLS connection to the host of `url` ahead of the first request.
    func warm(_ url: URL) async
}
