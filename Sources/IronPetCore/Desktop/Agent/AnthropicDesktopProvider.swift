import Foundation

/// The desktop agent's model on the Anthropic Messages API: streamed over server-sent events, with each tool call run as soon as its
/// arguments finish (`eager_input_streaming`). Low effort keeps it fast; Haiku 5 also runs with thinking off.
package struct AnthropicDesktopProvider: DesktopModelProvider {
    package static let defaultModel = "claude-sonnet-5-5"
    package static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    package static let version = "2026-10-21"

    package let model: String
    private let key: @Sendable () -> String?
    private let transport: DesktopModelTransport
    private let reporter: DesktopUsageReporter?
    private let stall: DesktopStallGuard
    /// The level the task starts at: the top-level `output_config.effort` of every request of the task (part BA).
    private let effort: DesktopEffortLevel

    /// `key` is read for every turn. `reporter` records each request's tokens, also when it is dropped or fails. `effort` is the start level.
    package init(model: String = AnthropicDesktopProvider.defaultModel, key: @escaping @Sendable () -> String?, transport: DesktopModelTransport,
                reporter: DesktopUsageReporter? = nil, stall: DesktopStallGuard = DesktopStallGuard(), effort: DesktopEffortLevel = .low) {
        self.effort = effort
        self.reporter = reporter
        self.stall = stall
        self.model = model
        self.key = key
        self.transport = transport
    }

    package var name: String { "Anthropic \(model)" }

    package var imageLimit: DesktopImageLimit { DesktopImageLimits.anthropic(model: model) }

    package var effortSupport: DesktopEffortSupport { DesktopModelOptions.takesPerMessageEffort(anthropic: model) ? .perMessage : .none }

    /// The beta header for an effort-only system message. Sent on every request of a task on a model that has it.
    static let effortBeta = "mid-conversation-output-config-2026-07-01"

    package var summaryWriter: DesktopSummaryWriter? {
        AnthropicSummaryWriter(key: key, transport: transport, reporter: reporter)
    }

    package func warm() async { await transport.warm(Self.endpoint) }

    /// The request body for a turn. Public to the module so a test can read it.
    ///
    /// Two cache breakpoints: the system text (which caches the tools before it) and the last block of the stored history. The screen
    /// follows as the last blocks of the last user message, after the breakpoint, so it is the only new input of a step besides the
    /// step itself. Every body is serialized with sorted keys, so the cached prefix is the same bytes on every step.
    package func body(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef]) throws -> Data {
        var messages = Self.wire(history, effortChanges: effortSupport == .perMessage)
        Self.markCache(&messages)
        Self.append(screen, to: &messages)
        var body: [String: Any] = [
            "model": model, "max_tokens": Self.maxTokens, "stream": true,
            "tools": tools.map { ["name": $0.name, "description": $0.description, "input_schema": $0.schema, "eager_input_streaming": true] as [String: Any] },
            "messages": messages,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
        ]
        let options = DesktopModelOptions.anthropic(model: model, effort: effort)
        body["output_config"] = ["effort": options.effort]
        if let thinking = options.thinking { body["thinking"] = ["type": thinking] }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// The same for every request, at every effort level. Thinking counts toward it and 4,096 is too little at high effort. Only the
    /// tokens used are billed, and a value that never changes does not touch the cache.
    static let maxTokens = 32_000

    /// Puts `cache_control` on the last content block of the last user message. An effort-only system message may follow it.
    static func markCache(_ messages: inout [[String: Any]]) {
        guard let index = messages.lastIndex(where: { $0["role"] as? String != "system" }) else { return }
        var last = messages[index]
        defer { messages[index] = last }
        let mark: [String: Any] = ["type": "ephemeral"]
        if let text = last["content"] as? String {
            last["content"] = [["type": "text", "text": text, "cache_control": mark] as [String: Any]]
        } else if var blocks = last["content"] as? [[String: Any]], !blocks.isEmpty {
            blocks[blocks.count - 1]["cache_control"] = mark
            last["content"] = blocks
        }
    }

    /// An image block. `oversized_image: "error"` makes the server refuse an image over its limit instead of scaling it down, which
    /// would move every click.
    private static func image(_ picture: DesktopPicture) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": picture.mediaType, "data": picture.data.base64EncodedString()],
         "transformations": ["oversized_image": "error"]]
    }

    /// The screen as the last blocks of the last user message: its text, each extra picture with its caption, the current picture.
    static func append(_ screen: DesktopScreenBlock, to messages: inout [[String: Any]]) {
        guard let index = messages.lastIndex(where: { $0["role"] as? String != "system" }) else { return }
        var last = messages[index]
        defer { messages[index] = last }
        var blocks: [[String: Any]]
        if let text = last["content"] as? String { blocks = [["type": "text", "text": text]] } else { blocks = last["content"] as? [[String: Any]] ?? [] }
        if !screen.text.isEmpty { blocks.append(["type": "text", "text": screen.text]) }
        for extra in screen.extras {
            if let caption = extra.caption { blocks.append(["type": "text", "text": caption]) }
            blocks.append(image(extra))
        }
        // The tiles (or the one picture) first, then the working region: all after the cache breakpoint.
        for picture in screen.sentPictures.dropFirst(screen.extras.count) { blocks.append(image(picture)) }
        last["content"] = blocks
    }

    /// The history as Messages API messages, text only. With `effortChanges`, a result that carries a new effort level is followed by an
    /// effort-only system message: `{"role": "system", "content": [], "output_config": {"effort": "<level>"}}`. It stays in place for the
    /// rest of the task, so every later request starts with the same bytes.
    package static func wire(_ history: [DesktopMessage], effortChanges: Bool = false) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for message in history {
            switch message {
            case .user(let text):
                messages.append(["role": "user", "content": text])
            case .assistant(let text, let calls, _):
                var content: [[String: Any]] = []
                if !text.isEmpty { content.append(["type": "text", "text": text]) }
                for call in calls { content.append(["type": "tool_use", "id": call.id, "name": call.name, "input": call.args]) }
                messages.append(["role": "assistant", "content": content])
            case .results(let results, let note):
                var content: [[String: Any]] = []
                for (index, result) in results.enumerated() {
                    var text = result.outcome.text
                    if index == results.count - 1, !note.isEmpty { text += "\n\n" + note }
                    var block: [String: Any] = ["type": "tool_result", "tool_use_id": result.call.id, "content": [["type": "text", "text": text]]]
                    if result.outcome.isError { block["is_error"] = true }
                    content.append(block)
                }
                messages.append(["role": "user", "content": content])
                if effortChanges, let level = results.last(where: { $0.effort != nil })?.effort {
                    messages.append(["role": "system", "content": [Any](), "output_config": ["effort": level]])
                }
            }
        }
        return messages
    }

    package func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                      run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no Anthropic key.") }
        var headers = ["content-type": "application/json", "x-api-key": key, "anthropic-version": Self.version]
        if effortSupport == .perMessage { headers["anthropic-beta"] = Self.effortBeta }
        let request = DesktopHTTPRequest(url: Self.endpoint, headers: headers,
                                         body: try body(history: history, screen: screen, system: system, tools: tools))
        // High effort may think for a minute with no token.
        let level = DesktopEffort.level(in: history, start: effort)
        return try await DesktopStreamTurn(name: "Anthropic", providerID: "anthropic", model: model, transport: transport, reporter: reporter,
                                           stall: stall.forEffort(level), classifier: .anthropic, errorMessage: { AnthropicStream.errorMessage(in: $0) })
            .run(request, reader: { AnthropicStream(start: $0) }, run: run)
    }
}

/// Reads the server-sent events of a Messages API stream one line at a time.
package struct AnthropicStream {
    package enum Event: @unchecked Sendable {
        /// A tool call whose arguments are complete.
        case toolCall(DesktopToolCall)
    }

    private var blocks: [Int: [String: Any]] = [:]
    private var partial: [Int: String] = [:]
    package private(set) var text = ""
    package private(set) var stopReason = ""
    /// The tokens the stream has reported so far. `message_start` has the input and cache counts, `message_delta` the running output.
    package private(set) var usage = DesktopUsage()
    /// Seconds from `start` to the first `content_block_delta`. Nil until one arrives, or when no start was given.
    package private(set) var firstToken: TimeInterval?
    private let start: Date?
    private let clock: () -> Date

    /// `start` is when the request was sent. `clock` is injectable so a test controls the first token's time.
    package init(start: Date? = nil, clock: @escaping () -> Date = { Date() }) {
        self.start = start
        self.clock = clock
    }

    private mutating func read(_ raw: Any?) {
        guard let raw = raw as? [String: Any] else { return }
        if let value = raw["input_tokens"] as? Int { usage.input = value }
        if let value = raw["output_tokens"] as? Int { usage.output = value }
        if let value = raw["cache_read_input_tokens"] as? Int { usage.cacheRead = value }
        if let value = raw["cache_creation_input_tokens"] as? Int { usage.cacheWrite = value }
    }

    package static func json(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    package static func errorMessage(in body: String) -> String? {
        (json(body)?["error"] as? [String: Any])?["message"] as? String
    }

    package mutating func feed(_ line: String) throws -> [Event] {
        guard line.hasPrefix("data:"), let event = Self.json(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)) else { return [] }
        let index = event["index"] as? Int ?? 0
        switch event["type"] as? String {
        case "message_start":
            read((event["message"] as? [String: Any])?["usage"])
        case "content_block_start":
            blocks[index] = event["content_block"] as? [String: Any] ?? [:]
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { break }
            if firstToken == nil, let start { firstToken = clock().timeIntervalSince(start) }
            switch delta["type"] as? String {
            case "text_delta": text += delta["text"] as? String ?? ""
            case "input_json_delta": partial[index, default: ""] += delta["partial_json"] as? String ?? ""
            default: break
            }
        case "content_block_stop":
            guard let block = blocks[index], block["type"] as? String == "tool_use" else { break }
            let raw = partial[index] ?? ""
            let input: [String: Any]? = raw.isEmpty ? [:] : Self.json(raw)
            var call = DesktopToolCall(id: block["id"] as? String ?? "", name: block["name"] as? String ?? "", args: input ?? [:])
            call.malformed = input == nil
            return [.toolCall(call)]
        case "message_delta":
            read(event["usage"])
            if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String { stopReason = reason }
        case "error":
            throw DesktopProviderError("Anthropic: \((event["error"] as? [String: Any])?["message"] as? String ?? "stream error")")
        default:
            break
        }
        return []
    }
}

/// Writes the summary of a long task with the cheap model, in one request with no tools and no streaming.
package struct AnthropicSummaryWriter: DesktopSummaryWriter {
    package static let model = "claude-haiku-5-5"
    private let key: @Sendable () -> String?
    private let transport: DesktopModelTransport
    private let reporter: DesktopUsageReporter?

    package init(key: @escaping @Sendable () -> String?, transport: DesktopModelTransport, reporter: DesktopUsageReporter? = nil) {
        self.key = key
        self.transport = transport
        self.reporter = reporter
    }

    package var model: String { Self.model }

    package func body(_ text: String) throws -> Data {
        try body(system: DesktopCompaction.system, text: text, maxTokens: DesktopCompaction.maxTokens)
    }

    package func body(system: String, text: String, maxTokens: Int) throws -> Data {
        var body: [String: Any] = [
            "model": Self.model, "max_tokens": maxTokens, "stream": false,
            "system": system,
            "messages": [["role": "user", "content": text]],
        ]
        body["thinking"] = ["type": "disabled"]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    package func summarize(_ text: String) async throws -> DesktopSummary {
        try await complete(system: DesktopCompaction.system, text: text, maxTokens: DesktopCompaction.maxTokens)
    }

    package func complete(system: String, text: String, maxTokens: Int) async throws -> DesktopSummary {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no Anthropic key.") }
        let request = DesktopHTTPRequest(url: AnthropicDesktopProvider.endpoint,
                                         headers: ["content-type": "application/json", "x-api-key": key, "anthropic-version": AnthropicDesktopProvider.version],
                                         body: try body(system: system, text: text, maxTokens: maxTokens))
        let start = Date()
        let answer = try await transport.stream(request)
        var raw = ""
        for try await line in answer.lines { raw += line; if raw.count > 200_000 { break } }
        guard answer.status == 200 else {
            throw DesktopProviderError("Anthropic HTTP \(answer.status): \(AnthropicStream.errorMessage(in: raw) ?? String(raw.prefix(300)))")
        }
        guard let json = AnthropicStream.json(raw) else { throw DesktopProviderError("The summary answer was not JSON.") }
        let blocks = json["content"] as? [[String: Any]] ?? []
        let summary = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        var usage = DesktopUsage()
        if let raw = json["usage"] as? [String: Any] {
            usage = DesktopUsage(input: raw["input_tokens"] as? Int, output: raw["output_tokens"] as? Int,
                                 cacheRead: raw["cache_read_input_tokens"] as? Int, cacheWrite: raw["cache_creation_input_tokens"] as? Int)
        }
        reporter?.report(provider: "anthropic", model: Self.model, duration: Date().timeIntervalSince(start), usage: usage)
        return DesktopSummary(text: summary, usage: usage.isEmpty ? nil : usage,
                              cost: reporter?.cost(provider: "anthropic", model: Self.model, usage: usage))
    }
}
