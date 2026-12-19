import Foundation

/// One message of the agent's own small context. The loop owns the history and the provider turns it into its wire format, so a
/// provider holds no state between turns. A message holds text only: the screen goes to the provider as a `DesktopScreenBlock`, and
/// is never stored, so every request starts with the bytes of the one before it.
package enum DesktopMessage: @unchecked Sendable {
    /// The request.
    case user(String)
    /// What the model said and the calls it made, in order.
    /// `opaque` holds the reasoning items a provider asked to have passed back unchanged (raw JSON text, set once when the turn is added).
    /// Only the OpenAI provider reads them.
    case assistant(text: String, calls: [DesktopToolCall], opaque: [String] = [])
    /// The result of every call of the last turn, then what the loop added after them (the sentences the user said, a reminder).
    case results([Result], note: String)

    package struct Result: @unchecked Sendable {
        package var call: DesktopToolCall
        package var outcome: DesktopToolResult
        /// A new effort level (`low`, `medium` or `high`) that goes out with this result (part BA). Set on the last result of a step whose level
        /// changed, and nil otherwise. The providers read the changes from here, so a request carries them in place and the cached prefix
        /// never changes.
        package var effort: String?

        package init(call: DesktopToolCall, outcome: DesktopToolResult, effort: String? = nil) {
            self.call = call
            self.outcome = outcome
            self.effort = effort
        }
    }
}

/// A picture for the model.
package struct DesktopPicture: Sendable, Equatable {
    package var data: Data
    /// `image/jpeg` or `image/png`.
    package var mediaType: String
    package var width: Int
    package var height: Int
    /// A line that says what the picture is. Nil for the current screen.
    package var caption: String?

    /// A picture from bytes of either kind: JPEG when they start with the JPEG marker, else PNG.
    package static func sniffed(_ data: Data, caption: String? = nil) -> DesktopPicture {
        DesktopPicture(data: data, mediaType: data.starts(with: [0xFF, 0xD8]) ? "image/jpeg" : "image/png", caption: caption)
    }

    package init(data: Data, mediaType: String = "image/png", width: Int = 0, height: Int = 0, caption: String? = nil) {
        self.data = data
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.caption = caption
    }
}

/// What the model sees now, after the stored history: the text of the screen, the picture of it, and any picture it asked for. It is
/// the last thing of every request and is never kept.
package struct DesktopScreenBlock: Sendable, Equatable {
    package var text: String
    package var picture: DesktopPicture?
    /// The tiles of `picture`, in order, when the screen is sent in tiles (part AZ). The providers send these instead of `picture`.
    /// Empty for a screen that is one picture.
    package var tiles: [DesktopPicture] = []
    package var extras: [DesktopPicture]
    /// The working region at full resolution, sent after the main picture (part AY). Nil without a working region.
    package var region: DesktopPicture?
    /// What the frame JSON says about that picture.
    package var regionFacts: DesktopRegionFacts?
    /// Helper log lines for how this block came about (frames dropped, a window not read). Never sent to the model.
    package var log: [String]
    /// What was measured about the picture of this step. Never sent to the model as such: the text carries what it needs.
    package var frame: DesktopFrameFacts?

    package init(text: String, picture: DesktopPicture? = nil, extras: [DesktopPicture] = [], region: DesktopPicture? = nil, regionFacts: DesktopRegionFacts? = nil, log: [String] = [], frame: DesktopFrameFacts? = nil) {
        self.frame = frame
        self.region = region
        self.regionFacts = regionFacts
        self.text = text
        self.picture = picture
        self.extras = extras
        self.log = log
    }
}

extension DesktopScreenBlock {
    /// The pictures of the screen as every provider sends them: the extras, then the tiles (or the one picture), then the working region.
    package var sentPictures: [DesktopPicture] {
        extras + (tiles.isEmpty ? (picture.map { [$0] } ?? []) : tiles) + (region.map { [$0] } ?? [])
    }

    /// The window's text for a step with no picture, cut to the size of the element list.
    package static func cut(_ text: String, maxBytes: Int = DesktopScreenElements.maxBytes) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if out.utf8.count + line.utf8.count + 1 > maxBytes { break }
            out += (out.isEmpty ? "" : "\n") + line
        }
        return out + "\n(cut)"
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
    /// Seconds from sending the request to the first streamed token (text or tool input). Nil when the provider does not stream tokens (Codex).
    package var firstToken: TimeInterval?
    /// Seconds from sending the request to the end of the stream.
    package var total: TimeInterval
    /// The tokens the provider reported for this request. Nil when it reports none (the ChatGPT plan through Codex).
    package var usage: DesktopUsage?
    /// What this request cost in USD, from the saved price list. Nil when the usage or the price is not known.
    package var cost: Double?
    /// Reasoning items to pass back with the next request, as raw JSON text. Empty for the providers that keep none.
    package var opaque: [String] = []
    /// Seconds from sending the request to the first line of any kind, a ping included. Nil when no line arrived.
    package var firstByte: TimeInterval?
    /// Seconds from the first line to the end of the stream.
    package var streamTime: TimeInterval?
    /// Each try of the request, in order. One try unless the stream stalled.
    package var attempts: [DesktopAttempt] = []

    /// A copy that carries reasoning items to pass back with the next request.
    package func withOpaque(_ items: [String]) -> DesktopTurn {
        var copy = self
        copy.opaque = items
        return copy
    }

    package init(text: String, calls: [DesktopToolCall], stopReason: String, headers: TimeInterval, firstCall: TimeInterval?, total: TimeInterval,
                 usage: DesktopUsage? = nil, cost: Double? = nil, firstToken: TimeInterval? = nil) {
        self.firstToken = firstToken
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
    package static let stalledMessage = "The model stopped answering. Say continue to try again."

    package var message: String
    /// Set when the stream stalled on every try. The tries say how long each waited.
    package var attempts: [DesktopAttempt] = []
    /// The server answered 400 to a request that carried an effort change (part BA), so the loop turns `set_effort` off for the task.
    package var rejectedEffortUpdate = false
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }

    package static func stalled(attempts: [DesktopAttempt]) -> DesktopProviderError {
        var error = DesktopProviderError(stalledMessage)
        error.attempts = attempts
        return error
    }

    package var isStall: Bool { !attempts.isEmpty && message == Self.stalledMessage }
}

/// A model that drives the desktop. `turn` sends the history and streams the answer. It calls `run` for each tool call the moment
/// that call has finished streaming, while the model keeps writing, and returns when the stream ends. The loop executes the call in
/// `run` and keeps its result, so the provider never sees it until the next turn's history.
package protocol DesktopModelProvider: Sendable {
    /// What the pill and the log call this model.
    var name: String { get }
    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn
    /// Opens the connection early, while the user is still talking.
    func warm() async
    /// Writes the summary that replaces the older steps of a long task. Nil for a provider that keeps its own thread (Codex).
    var summaryWriter: DesktopSummaryWriter? { get }
    /// What this model accepts as an image (`DesktopImageLimits`). The screen's picture is sized by it.
    var imageLimit: DesktopImageLimit { get }
    /// How this model can change effort in the middle of a request (part BA). `.none` offers no `set_effort`.
    var effortSupport: DesktopEffortSupport { get }
}

extension DesktopModelProvider {
    package var imageLimit: DesktopImageLimit { DesktopImageLimits.claudeStandard }
    package var effortSupport: DesktopEffortSupport { .none }
    package func warm() async {}
    package var summaryWriter: DesktopSummaryWriter? { nil }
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
