import Foundation

/// The desktop agent's model on OpenAI Chat Completions: streamed over server-sent events, each tool call run as soon as its
/// arguments finish. Low reasoning effort keeps the GPT-5 and o-series models fast.
package struct OpenAIDesktopProvider: DesktopModelProvider {
    package static let defaultModel = "gpt-5-mini"
    package static let endpoint = URL(string: "https://api.openai.com/v1/chat/completions")!

    package let model: String
    private let key: @Sendable () -> String?
    private let transport: DesktopModelTransport
    private let reporter: DesktopUsageReporter?

    /// `key` is read for every turn. `reporter` records each request's tokens, also when it is dropped or fails.
    package init(model: String = OpenAIDesktopProvider.defaultModel, key: @escaping @Sendable () -> String?, transport: DesktopModelTransport,
                reporter: DesktopUsageReporter? = nil) {
        self.reporter = reporter
        self.model = model
        self.key = key
        self.transport = transport
    }

    package var name: String { "OpenAI \(model)" }

    package var summaryWriter: DesktopSummaryWriter? {
        OpenAISummaryWriter(key: key, transport: transport, reporter: reporter)
    }

    package func warm() async { await transport.warm(Self.endpoint) }

    /// The request body for a turn. Public to the module so a test can read it. OpenAI caches a prompt prefix of 1,024 tokens or more
    /// by itself, with no markers, so the stored history stays text only and the screen is the last message. Keys are sorted, so
    /// the prefix has the same bytes on every step.
    package func body(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef]) throws -> Data {
        var messages = Self.wire(history, system: system)
        messages.append(Self.screenMessage(screen))
        var body: [String: Any] = [
            "model": model, "stream": true, "stream_options": ["include_usage": true],
            "messages": messages,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema]] as [String: Any] },
        ]
        if model.hasPrefix("gpt-5") || model.hasPrefix("o") { body["reasoning_effort"] = "low" }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func picture(_ picture: DesktopPicture) -> [String: Any] {
        ["type": "image_url", "image_url": ["url": "data:\(picture.mediaType);base64,\(picture.data.base64EncodedString())"]]
    }

    /// The screen as one user message: its text, each extra picture with its caption, the current picture.
    static func screenMessage(_ screen: DesktopScreenBlock) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": screen.text]]
        for extra in screen.extras {
            if let caption = extra.caption { content.append(["type": "text", "text": caption]) }
            content.append(picture(extra))
        }
        if let current = screen.picture { content.append(picture(current)) }
        return ["role": "user", "content": content]
    }

    /// The history as Chat Completions messages, text only.
    package static func wire(_ history: [DesktopMessage], system: String) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for message in history {
            switch message {
            case .user(let text):
                messages.append(["role": "user", "content": text])
            case .assistant(let text, let calls):
                var entry: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text]
                if !calls.isEmpty {
                    entry["tool_calls"] = calls.map { call -> [String: Any] in
                        let arguments = (try? JSONSerialization.data(withJSONObject: call.args, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        return ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": arguments]]
                    }
                }
                messages.append(entry)
            case .results(let results, let note):
                for (index, result) in results.enumerated() {
                    var text = result.outcome.text
                    if index == results.count - 1, !note.isEmpty { text += "\n\n" + note }
                    messages.append(["role": "tool", "tool_call_id": result.call.id, "content": text])
                }
            }
        }
        return messages
    }

    package func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                      run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no OpenAI key.") }
        let request = DesktopHTTPRequest(url: Self.endpoint,
                                         headers: ["content-type": "application/json", "authorization": "Bearer \(key)"],
                                         body: try body(history: history, screen: screen, system: system, tools: tools))
        let start = Date()
        let answer = try await transport.stream(request)
        let headers = Date().timeIntervalSince(start)
        guard answer.status == 200 else {
            var text = ""
            do { for try await line in answer.lines { text += line; if text.count > 2_000 { break } } } catch {}
            throw DesktopProviderError("OpenAI HTTP \(answer.status): \(OpenAIStream.errorMessage(in: text) ?? String(text.prefix(300)))")
        }
        var reader = OpenAIStream(start: start)
        var calls: [DesktopToolCall] = []
        var firstCall: TimeInterval?
        var held: [DesktopToolCall] = []
        func execute(_ finished: [DesktopToolCall]) async {
            for call in finished {
                if firstCall == nil { firstCall = Date().timeIntervalSince(start) }
                calls.append(call)
                if !held.isEmpty || DesktopAgentTools.afterStream.contains(call.name) { held.append(call) } else { _ = await run(call) }
            }
        }
        do {
            for try await line in answer.lines {
                try Task.checkCancellation()
                await execute(try reader.feed(line))
            }
        } catch {
            reporter?.report(provider: "openai", model: model, duration: Date().timeIntervalSince(start), usage: reader.usage)
            throw error
        }
        reporter?.report(provider: "openai", model: model, duration: Date().timeIntervalSince(start), usage: reader.usage)
        await execute(reader.finish())
        for call in held { _ = await run(call) }
        return DesktopTurn(text: reader.text, calls: calls, stopReason: reader.stopReason, headers: headers, firstCall: firstCall,
                           total: Date().timeIntervalSince(start), usage: reader.usage.isEmpty ? nil : reader.usage,
                           cost: reporter?.cost(provider: "openai", model: model, usage: reader.usage), firstToken: reader.firstToken)
    }
}

/// Reads the server-sent events of a Chat Completions stream one line at a time. A tool call is complete when the next call starts
/// (its index is higher) or the choice finishes, so the earlier call can run while the later ones still stream.
package struct OpenAIStream {
    private struct Partial {
        var id = ""
        var name = ""
        var arguments = ""
        var done = false
    }

    private var partials: [Int: Partial] = [:]
    package private(set) var text = ""
    package private(set) var stopReason = ""
    /// The tokens of the final chunk, which `stream_options.include_usage` asks for. Cached prompt tokens are split out of the input.
    package private(set) var usage = DesktopUsage()
    /// Seconds from `start` to the first chunk with `content` or `tool_calls`. Nil until one arrives, or when no start was given.
    package private(set) var firstToken: TimeInterval?
    private let start: Date?
    private let clock: () -> Date

    package init(start: Date? = nil, clock: @escaping () -> Date = { Date() }) {
        self.start = start
        self.clock = clock
    }

    package static func errorMessage(in body: String) -> String? {
        (AnthropicStream.json(body)?["error"] as? [String: Any])?["message"] as? String
    }

    /// The calls whose arguments are complete after this line, in order.
    package mutating func feed(_ line: String) throws -> [DesktopToolCall] {
        guard line.hasPrefix("data:") else { return [] }
        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return finish() }
        guard let event = AnthropicStream.json(payload) else { return [] }
        if let error = event["error"] as? [String: Any] {
            throw DesktopProviderError("OpenAI: \(error["message"] as? String ?? "stream error")")
        }
        if let raw = event["usage"] as? [String: Any], let prompt = raw["prompt_tokens"] as? Int {
            let cached = (raw["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
            usage = DesktopUsage(input: max(prompt - cached, 0), output: raw["completion_tokens"] as? Int, cacheRead: cached)
        }
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return [] }
        var finished: [DesktopToolCall] = []
        let delta = choice["delta"] as? [String: Any] ?? [:]
        if firstToken == nil, let start, delta["content"] is String || delta["tool_calls"] is [[String: Any]] {
            firstToken = clock().timeIntervalSince(start)
        }
        if let content = delta["content"] as? String { text += content }
        for piece in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let index = piece["index"] as? Int ?? 0
            // A higher index means every earlier call is complete.
            finished += complete(below: index)
            var partial = partials[index] ?? Partial()
            if let id = piece["id"] as? String { partial.id = id }
            if let function = piece["function"] as? [String: Any] {
                if let name = function["name"] as? String { partial.name += name }
                if let arguments = function["arguments"] as? String { partial.arguments += arguments }
            }
            partials[index] = partial
        }
        if let reason = choice["finish_reason"] as? String {
            stopReason = reason == "content_filter" ? "refusal" : reason
            finished += finish()
        }
        return finished
    }

    /// Completes every call that is still open. Call it when the stream ends.
    package mutating func finish() -> [DesktopToolCall] { complete(below: Int.max) }

    private mutating func complete(below limit: Int) -> [DesktopToolCall] {
        var finished: [DesktopToolCall] = []
        for index in partials.keys.sorted() where index < limit {
            guard var partial = partials[index], !partial.done else { continue }
            partial.done = true
            partials[index] = partial
            let arguments: [String: Any]? = partial.arguments.isEmpty ? [:] : AnthropicStream.json(partial.arguments)
            var call = DesktopToolCall(id: partial.id, name: partial.name, args: arguments ?? [:])
            call.malformed = arguments == nil
            finished.append(call)
        }
        return finished
    }
}

/// Writes the summary of a long task with the cheap model, in one request with no tools and no streaming.
package struct OpenAISummaryWriter: DesktopSummaryWriter {
    package static let model = "gpt-5-mini"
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
        let body: [String: Any] = [
            "model": Self.model, "max_completion_tokens": DesktopCompaction.maxTokens, "stream": false, "reasoning_effort": "low",
            "messages": [["role": "system", "content": DesktopCompaction.system], ["role": "user", "content": text]],
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    package func summarize(_ text: String) async throws -> DesktopSummary {
        guard let key = key(), !key.isEmpty else { throw DesktopProviderError("There is no OpenAI key.") }
        let request = DesktopHTTPRequest(url: OpenAIDesktopProvider.endpoint,
                                         headers: ["content-type": "application/json", "authorization": "Bearer \(key)"],
                                         body: try body(text))
        let start = Date()
        let answer = try await transport.stream(request)
        var raw = ""
        for try await line in answer.lines { raw += line; if raw.count > 200_000 { break } }
        guard answer.status == 200 else {
            throw DesktopProviderError("OpenAI HTTP \(answer.status): \(OpenAIStream.errorMessage(in: raw) ?? String(raw.prefix(300)))")
        }
        guard let json = AnthropicStream.json(raw) else { throw DesktopProviderError("The summary answer was not JSON.") }
        let message = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])
        let summary = message?["content"] as? String ?? ""
        var usage = DesktopUsage()
        if let raw = json["usage"] as? [String: Any], let prompt = raw["prompt_tokens"] as? Int {
            let cached = (raw["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
            usage = DesktopUsage(input: max(prompt - cached, 0), output: raw["completion_tokens"] as? Int, cacheRead: cached)
        }
        reporter?.report(provider: "openai", model: Self.model, duration: Date().timeIntervalSince(start), usage: usage)
        return DesktopSummary(text: summary, usage: usage.isEmpty ? nil : usage,
                              cost: reporter?.cost(provider: "openai", model: Self.model, usage: usage))
    }
}
